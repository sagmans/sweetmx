// Offline world clock defaults keys, city lookup, diacritic-insensitive search, and nearest-city queries.
// Consumes `packedCatalog` in `WorldClockCatalogData.swift` and keeps `WorldClockDefaultsKey` below `Settings/`.

import CoreGraphics
import Foundation

/// Shared `UserDefaults` keys for World Clock preferences owned by `WorldClock` so `Settings/`
/// reconcilers stay layered strictly above the domain module.
nonisolated enum WorldClockDefaultsKey {
    static let cities = "WorldClock.cities"
    static let homeCity = "WorldClock.homeCity"
}

/// Curated world city entry with geographic coordinates, IANA zone, and search aliases.
nonisolated struct WorldClockCity: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let country: String
    let countryCode: String
    let ianaIdentifier: String
    let latitude: Double
    let longitude: Double
    let searchAliases: [String]
}

/// Offline catalog of 319 curated cities and 260 IANA zone fallbacks decoded once lazily.
nonisolated enum WorldClockCatalog {
    /// Maximum number of world clock cities persisted in user preferences.
    static let maxSelectedCities = 10

    private enum Codec {
        static let coordinateScale = 100.0
        static let slugMaxLength = 64
        static let cityFieldCount = 8
        static let fallbackFieldCount = 2
        static let sectionMarker = "#IANA"
        static let fieldSeparator: Character = "|"
        static let aliasSeparator: Character = ","
        static let slugHyphen: UInt8 = 0x2D
        static let asciiZero: UInt8 = 0x30
        static let asciiNine: UInt8 = 0x39
        static let asciiLowerA: UInt8 = 0x61
        static let asciiLowerZ: UInt8 = 0x7A
        static let degreesToRadians = Double.pi / 180.0
        static let defaultSearchLimit = 12
        static let minimumFuzzyQueryLength = 2
        static let abbreviationLocale = Locale(identifier: "en_US")
        static let slashL = "\u{0142}"
        static let replacementL = "l"
        static let slashO = "\u{00F8}"
        static let replacementO = "o"
        static let strokeD = "\u{0111}"
        static let replacementD = "d"
        static let gmtPlusPrefix = "gmt+"
        static let gmtMinusPrefix = "gmt-"
        static let utcPrefix = "utc"
        static let gmtPrefixLength = 3
    }

    private enum Rank {
        static let exactName = 1_000_000
        static let exactAliasOrCode = 900_000
        static let namePrefix = 850_000
        static let nameWordPrefix = 800_000
        static let liveAbbreviationExact = 780_000
        static let aliasPrefix = 740_000
        static let nameSubstring = 650_000
        static let countryExactOrPrefix = 550_000
        static let ianaOrAliasSubstring = 450_000
        static let countrySubstring = 350_000
        static let fuzzyBase = 100_000
        static let fuzzyScale = 10
    }

    private struct SearchEntry: Sendable {
        let city: WorldClockCity
        let index: Int
        let foldedName: String
        let foldedNameBytes: ContiguousArray<UInt8>
        let foldedWords: [String]
        let foldedCountry: String
        let foldedCountryCode: String
        let foldedIANA: String
        let foldedAliases: [String]
    }

    private struct Storage: Sendable {
        let cities: [WorldClockCity]
        let byID: [String: WorldClockCity]
        let byIANA: [String: [WorldClockCity]]
        let fallbackByIANA: [String: WorldClockCity]
        let uniqueIANAs: [String]
        let timeZonesByIANA: [String: TimeZone]
        let staticAbbrsByIANA: [String: Set<String>]
        let entries: [SearchEntry]

        static func decode(from packed: StaticString) -> Storage {
            let raw = packed.withUTF8Buffer { String(bytes: $0, encoding: .utf8) ?? "" }
            var cities: [WorldClockCity] = []
            var byID: [String: WorldClockCity] = [:]
            var byIANA: [String: [WorldClockCity]] = [:]
            var fallbackByIANA: [String: WorldClockCity] = [:]
            var entries: [SearchEntry] = []
            var seenIANAs: Set<String> = []
            var uniqueIANAs: [String] = []
            var timeZonesByIANA: [String: TimeZone] = [:]
            var readingFallbacks = false

            for lineSub in raw.split(separator: "\n") {
                let line = String(lineSub)
                if line == Codec.sectionMarker {
                    readingFallbacks = true
                    continue
                }
                if readingFallbacks {
                    parseFallbackLine(line, cities: cities, into: &fallbackByIANA)
                    continue
                }
                guard let city = parseCityLine(line) else { continue }
                let index = cities.count
                cities.append(city)
                byID[city.id] = city
                byIANA[city.ianaIdentifier, default: []].append(city)
                if seenIANAs.insert(city.ianaIdentifier).inserted {
                    uniqueIANAs.append(city.ianaIdentifier)
                    if let tz = TimeZone(identifier: city.ianaIdentifier) {
                        timeZonesByIANA[city.ianaIdentifier] = tz
                    }
                }
                entries.append(makeSearchEntry(city: city, index: index))
            }

            return Storage(
                cities: cities,
                byID: byID,
                byIANA: byIANA,
                fallbackByIANA: fallbackByIANA,
                uniqueIANAs: uniqueIANAs,
                timeZonesByIANA: timeZonesByIANA,
                staticAbbrsByIANA: buildStaticAbbreviations(uniqueIANAs: uniqueIANAs, timeZonesByIANA: timeZonesByIANA),
                entries: entries
            )
        }
    }

    private static let storage = Storage.decode(from: packedCatalog)

    /// All curated cities in deterministic priority order.
    static var allCities: [WorldClockCity] {
        storage.cities
    }

    /// Looks up a curated city by exact lowercase slug identifier.
    static func city(id: String) -> WorldClockCity? {
        storage.byID[id]
    }

    /// True when `id` corresponds to a curated city in the catalog.
    static func contains(id: String) -> Bool {
        storage.byID[id] != nil
    }

    /// Validates both canonical slug syntax and membership in the curated catalog.
    static func isValidCityID(_ id: String) -> Bool {
        isValidSlugFormat(id) && contains(id: id)
    }

    /// Returns a cached `TimeZone` for known catalog identifiers, falling back to Foundation lookup.
    static func timeZone(for identifier: String) -> TimeZone? {
        storage.timeZonesByIANA[identifier] ?? TimeZone(identifier: identifier)
    }

    /// Validates lowercase ASCII slug format (`a-z`, `0-9`, `-`, 1...64 chars, no edge or double hyphens).
    static func isValidSlugFormat(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard !bytes.isEmpty, bytes.count <= Codec.slugMaxLength, bytes.first != Codec.slugHyphen, bytes.last != Codec.slugHyphen else { return false }
        var previousHyphen = false
        for byte in bytes {
            let isLower = byte >= Codec.asciiLowerA && byte <= Codec.asciiLowerZ
            let isDigit = byte >= Codec.asciiZero && byte <= Codec.asciiNine
            if byte == Codec.slugHyphen {
                if previousHyphen {
                    return false
                }
                previousHyphen = true
            } else if isLower || isDigit {
                previousHyphen = false
            } else {
                return false
            }
        }
        return true
    }

    /// Returns all curated cities sharing the exact IANA timezone identifier, canonical city first.
    static func cities(inTimeZone identifier: String) -> [WorldClockCity] {
        storage.byIANA[identifier] ?? []
    }

    /// Resolves a guaranteed non-nil home city for `timeZone`, honoring `preferredCityID` only
    /// when it is a valid catalog entry whose IANA identifier matches `timeZone.identifier`.
    static func resolveHomeCity(for timeZone: TimeZone, preferredCityID: String?) -> WorldClockCity {
        if let preferredCityID,
           let preferred = city(id: preferredCityID),
           preferred.ianaIdentifier == timeZone.identifier
        {
            return preferred
        }
        if let canonical = cities(inTimeZone: timeZone.identifier).first {
            return canonical
        }
        if let fallback = storage.fallbackByIANA[timeZone.identifier] {
            return fallback
        }
        let now = Date()
        let targetOffset = timeZone.secondsFromGMT(for: now)
        return storage.cities.min { lhs, rhs in
            let lhsDelta = abs((storage.timeZonesByIANA[lhs.ianaIdentifier]?.secondsFromGMT(for: now) ?? 0) - targetOffset)
            let rhsDelta = abs((storage.timeZonesByIANA[rhs.ianaIdentifier]?.secondsFromGMT(for: now) ?? 0) - targetOffset)
            return lhsDelta < rhsDelta
        } ?? storage.cities[0]
    }

    /// Searches cities with locale-independent diacritic/case folding across names, countries,
    /// ISO codes, aliases, IANA identifiers, and live timezone abbreviations.
    static func search(_ query: String, limit: Int = Codec.defaultSearchLimit) -> [WorldClockCity] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Array(storage.cities.prefix(limit))
        }
        let foldedQuery = foldSearchText(trimmed)
        guard !foldedQuery.isEmpty else { return [] }

        let liveAbbrs = liveAbbreviationsByIANA(at: Date())
        let queryBytes = ContiguousArray(foldedQuery.utf8)
        var scored: [(score: Int, index: Int, city: WorldClockCity)] = []

        for entry in storage.entries {
            let iana = entry.city.ianaIdentifier
            let staticAbbrs = storage.staticAbbrsByIANA[iana] ?? []
            let liveAbbr = liveAbbrs[iana]
            let score = exactOrPrefixScore(entry, foldedQuery: foldedQuery, staticAbbrs: staticAbbrs, liveAbbr: liveAbbr)
                ?? substringOrFuzzyScore(
                    entry,
                    foldedQuery: foldedQuery,
                    queryBytes: queryBytes,
                    staticAbbrs: staticAbbrs,
                    liveAbbr: liveAbbr
                )
            if score > 0 {
                scored.append((score, entry.index, entry.city))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.index < rhs.index
        }
        return scored.prefix(limit).map(\.city)
    }

    /// Returns the closest city whose projected pin lies within `maxDistance` points of `point`.
    static func nearestCity(
        at point: CGPoint,
        in size: CGSize,
        projection: WorldClockProjection = WorldClockProjection(),
        maxDistance: CGFloat = .infinity
    ) -> WorldClockCity? {
        guard size.width > 0, size.height > 0,
              point.x.isFinite, point.y.isFinite,
              maxDistance >= 0
        else {
            return nil
        }
        var bestCity: WorldClockCity?
        var bestDistance = maxDistance
        for city in storage.cities {
            let projected = projection.point(longitude: city.longitude, latitude: city.latitude, in: size)
            let distance = hypot(projected.x - point.x, projected.y - point.y)
            if distance <= bestDistance {
                bestDistance = distance
                bestCity = city
            }
        }
        return bestCity
    }

    /// Returns the geographically closest curated city to `(latitude, longitude)` by great-circle distance.
    static func nearestCity(latitude: Double, longitude: Double) -> WorldClockCity {
        let targetLat = latitude * Codec.degreesToRadians
        let targetLon = longitude * Codec.degreesToRadians
        return storage.cities.min { lhs, rhs in
            sphericalAngle(lat1: targetLat, lon1: targetLon, city: lhs)
                < sphericalAngle(lat1: targetLat, lon1: targetLon, city: rhs)
        } ?? storage.cities[0]
    }

    private static func parseCityLine(_ line: String) -> WorldClockCity? {
        let fields = line.split(separator: Codec.fieldSeparator, omittingEmptySubsequences: false)
        guard fields.count == Codec.cityFieldCount,
              let latQ = Int(fields[5]),
              let lonQ = Int(fields[6])
        else {
            return nil
        }
        let aliases = fields[7].isEmpty ? [] : fields[7].split(separator: Codec.aliasSeparator).map(String.init)
        return WorldClockCity(
            id: String(fields[0]),
            name: String(fields[1]),
            country: String(fields[2]),
            countryCode: String(fields[3]),
            ianaIdentifier: String(fields[4]),
            latitude: Double(latQ) / Codec.coordinateScale,
            longitude: Double(lonQ) / Codec.coordinateScale,
            searchAliases: aliases
        )
    }

    private static func parseFallbackLine(
        _ line: String,
        cities: [WorldClockCity],
        into map: inout [String: WorldClockCity]
    ) {
        let fields = line.split(separator: Codec.fieldSeparator, omittingEmptySubsequences: false)
        guard fields.count == Codec.fallbackFieldCount,
              let index = Int(fields[1]),
              cities.indices.contains(index)
        else {
            return
        }
        map[String(fields[0])] = cities[index]
    }

    private static func makeSearchEntry(city: WorldClockCity, index: Int) -> SearchEntry {
        let foldedName = foldSearchText(city.name)
        let foldedWords = foldedName.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        let foldedIANA = foldSearchText(city.ianaIdentifier.replacingOccurrences(of: "_", with: " "))
        return SearchEntry(
            city: city,
            index: index,
            foldedName: foldedName,
            foldedNameBytes: ContiguousArray(foldedName.utf8),
            foldedWords: foldedWords,
            foldedCountry: foldSearchText(city.country),
            foldedCountryCode: foldSearchText(city.countryCode),
            foldedIANA: foldedIANA,
            foldedAliases: city.searchAliases.map(foldSearchText)
        )
    }

    private static func buildStaticAbbreviations(
        uniqueIANAs: [String],
        timeZonesByIANA: [String: TimeZone]
    ) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        map.reserveCapacity(uniqueIANAs.count)
        for identifier in uniqueIANAs {
            guard let tz = timeZonesByIANA[identifier] else { continue }
            var tokens: Set<String> = []
            for raw in [
                tz.localizedName(for: .shortStandard, locale: Codec.abbreviationLocale),
                tz.localizedName(for: .shortDaylightSaving, locale: Codec.abbreviationLocale),
                tz.localizedName(for: .shortGeneric, locale: Codec.abbreviationLocale),
            ] {
                insertAbbreviationToken(raw, into: &tokens)
            }
            map[identifier] = tokens
        }
        for (abbr, target) in TimeZone.abbreviationDictionary {
            let resolved = timeZonesByIANA[target]?.identifier ?? TimeZone(identifier: target)?.identifier ?? target
            let folded = foldSearchText(abbr)
            map[target, default: []].insert(folded)
            map[resolved, default: []].insert(folded)
        }
        return map
    }

    private static func liveAbbreviationsByIANA(at date: Date) -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(storage.uniqueIANAs.count)
        for identifier in storage.uniqueIANAs {
            guard let tz = storage.timeZonesByIANA[identifier],
                  let raw = tz.abbreviation(for: date),
                  !raw.isEmpty
            else { continue }
            map[identifier] = foldSearchText(raw)
        }
        return map
    }

    private static func utcAlias(of foldedAbbreviation: String) -> String? {
        guard foldedAbbreviation.hasPrefix(Codec.gmtPlusPrefix)
            || foldedAbbreviation.hasPrefix(Codec.gmtMinusPrefix)
        else { return nil }
        return Codec.utcPrefix + foldedAbbreviation.dropFirst(Codec.gmtPrefixLength)
    }

    private static func insertAbbreviationToken(_ raw: String?, into tokens: inout Set<String>) {
        guard let raw, !raw.isEmpty else { return }
        let folded = foldSearchText(raw)
        tokens.insert(folded)
        if let alias = utcAlias(of: folded) {
            tokens.insert(alias)
        }
    }

    private static func matchesLiveAbbreviation(
        staticAbbrs: Set<String>,
        liveAbbr: String?,
        query: String,
        prefixMatch: Bool
    ) -> Bool {
        if prefixMatch {
            if staticAbbrs.contains(where: { $0.hasPrefix(query) }) {
                return true
            }
            guard let liveAbbr else { return false }
            return liveAbbr.hasPrefix(query) || (utcAlias(of: liveAbbr)?.hasPrefix(query) ?? false)
        }
        if staticAbbrs.contains(query) {
            return true
        }
        guard let liveAbbr else { return false }
        return liveAbbr == query || utcAlias(of: liveAbbr) == query
    }

    private static func exactOrPrefixScore(
        _ entry: SearchEntry,
        foldedQuery: String,
        staticAbbrs: Set<String>,
        liveAbbr: String?
    ) -> Int? {
        if entry.foldedName == foldedQuery {
            return Rank.exactName
        }
        if entry.foldedAliases.contains(foldedQuery) || entry.foldedCountryCode == foldedQuery {
            return Rank.exactAliasOrCode
        }
        if entry.foldedName.hasPrefix(foldedQuery) {
            return Rank.namePrefix
        }
        if entry.foldedWords.contains(where: { $0.hasPrefix(foldedQuery) }) {
            return Rank.nameWordPrefix
        }
        if matchesLiveAbbreviation(staticAbbrs: staticAbbrs, liveAbbr: liveAbbr, query: foldedQuery, prefixMatch: false) {
            return Rank.liveAbbreviationExact
        }
        if entry.foldedAliases.contains(where: { $0.hasPrefix(foldedQuery) }) {
            return Rank.aliasPrefix
        }
        return nil
    }

    private static func substringOrFuzzyScore(
        _ entry: SearchEntry,
        foldedQuery: String,
        queryBytes: ContiguousArray<UInt8>,
        staticAbbrs: Set<String>,
        liveAbbr: String?
    ) -> Int {
        if entry.foldedName.contains(foldedQuery) {
            return Rank.nameSubstring
        }
        if entry.foldedCountry == foldedQuery || entry.foldedCountry.hasPrefix(foldedQuery) {
            return Rank.countryExactOrPrefix
        }
        if entry.foldedIANA.contains(foldedQuery)
            || entry.foldedAliases.contains(where: { $0.contains(foldedQuery) })
            || matchesLiveAbbreviation(staticAbbrs: staticAbbrs, liveAbbr: liveAbbr, query: foldedQuery, prefixMatch: true)
        {
            return Rank.ianaOrAliasSubstring
        }
        if entry.foldedCountry.contains(foldedQuery) {
            return Rank.countrySubstring
        }
        guard foldedQuery.count >= Codec.minimumFuzzyQueryLength else { return 0 }
        let fuzzy = FuzzyMatcher.matchWithIndicesUTF8(queryBytes: queryBytes, candidateBytes: entry.foldedNameBytes)
        return fuzzy.score > 0 ? Rank.fuzzyBase + fuzzy.score / Rank.fuzzyScale : 0
    }

    private static func foldSearchText(_ text: String) -> String {
        FuzzyText.foldPOSIX(text)
            .replacingOccurrences(of: Codec.slashL, with: Codec.replacementL)
            .replacingOccurrences(of: Codec.slashO, with: Codec.replacementO)
            .replacingOccurrences(of: Codec.strokeD, with: Codec.replacementD)
    }

    private static func sphericalAngle(lat1: Double, lon1: Double, city: WorldClockCity) -> Double {
        let lat2 = city.latitude * Codec.degreesToRadians
        let lon2 = city.longitude * Codec.degreesToRadians
        let dLat = lat2 - lat1
        let dLon = lon2 - lon1
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * asin(min(1, sqrt(h)))
    }
}
