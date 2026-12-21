// Observable state, time/offset formatting, persistence, and intents for World Clock.
//
// Keeps time arithmetic, catalog search, Home city fallback, and pinned-city persistence decoupled
// from AppKit windows and SwiftUI views so model behavior is fully testable without UI hosting.

import Foundation
import Observation

/// Formatted clock readout for one catalog city relative to the active Home timezone and instant.
struct WorldClockDisplayedClock: Equatable {
    let formattedTime: String
    let offsetLabel: String
    let dayDeltaLabel: String
    let timeZoneAbbreviation: String
}

/// Observable state and intents driving SweetMX's floating World Clock panel.
@Observable
final class WorldClockModel {
    private static let gregorianCalendarTemplate = Calendar(identifier: .gregorian)
    private static let gregorianUTC: Calendar = {
        var calendar = gregorianCalendarTemplate
        calendar.timeZone = .gmt
        return calendar
    }()

    /// Whether the panel is logically open; turns false immediately when closing starts.
    private(set) var isPresented = false
    /// Active system timezone captured on `open(now:timeZone:)` or injected in tests.
    private(set) var homeTimeZone: TimeZone
    /// Resolved Home city matching `homeTimeZone` and honoring `preferredHomeCityID` when compatible.
    private(set) var homeCity: WorldClockCity
    /// Ordered list of user-pinned cities (max 10, never containing `homeCity.id`).
    private(set) var selectedCities: [WorldClockCity] = []
    /// Persisted Home city slug override; preserved across travel into other timezones.
    private(set) var preferredHomeCityID: String?
    /// Current wall-clock instant updated by `open` and minute-aligned ticks.
    private(set) var liveDate: Date
    /// Scrubbed Home minutes (`0...1425`), or `nil` while displaying Live Now.
    private(set) var scrubbedHomeMinutes: Int?
    /// Live search field text driving the floating city dropdown.
    private(set) var searchQuery = ""
    /// Ranked catalog matches for `searchQuery`.
    private(set) var searchResults: [WorldClockCity] = []
    /// Highlighted row inside `searchResults`, or `nil` when empty.
    private(set) var selectedSearchIndex: Int?
    /// Whether the inline Home-city chooser overlay is open.
    private(set) var isHomePickerPresented = false
    /// Transient notice shown when the user tries to pin beyond the 10-city limit.
    private(set) var limitNotice: String?
    /// Monotonic counter incremented when `⌘F` requests search field focus.
    private(set) var searchFocusNonce = 0

    /// Invoked when `handleEscape()` closes the panel or UI close button dismisses it.
    @ObservationIgnored var onDismiss: (() -> Void)?
    /// Invoked whenever `isPreviewing` changes so the controller starts or stops the live ticker.
    @ObservationIgnored var onPreviewStateChanged: (() -> Void)?
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var homeCalendar: Calendar

    /// True while the user is scrubbing a simulated local hour instead of viewing live time.
    var isPreviewing: Bool {
        scrubbedHomeMinutes != nil
    }

    /// True when the search dropdown has a non-empty query to display.
    var isSearchDropdownVisible: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True when keyboard arrows and Return should navigate and confirm `searchResults`.
    var hasActiveSearchResults: Bool {
        isSearchDropdownVisible && !searchResults.isEmpty
    }

    /// Instant currently rendered on the map terminator and every city readout.
    var effectiveDate: Date {
        guard let scrubbedHomeMinutes else { return liveDate }
        return Self.date(forHomeMinutes: scrubbedHomeMinutes, onDayOf: liveDate, in: homeCalendar)
    }

    /// Current slider value aligned to 15-minute steps (`0...1425`) so live binding never drifts.
    var sliderMinutes: Int {
        if let scrubbedHomeMinutes {
            return scrubbedHomeMinutes
        }
        let components = homeCalendar.dateComponents([.hour, .minute], from: liveDate)
        let rawMinutes = (components.hour ?? 0) * WorldClockTokens.Slider.minutesPerHour + (components.minute ?? 0)
        return Self.snapSliderMinutes(Double(rawMinutes))
    }

    /// Rounds raw slider minutes to the nearest 15-minute step within `[0, 1425]`.
    static func snapSliderMinutes(_ rawMinutes: Double) -> Int {
        let step = WorldClockTokens.Slider.stepMinutes
        let rounded = Int((rawMinutes / Double(step)).rounded()) * step
        return min(max(rounded, WorldClockTokens.Slider.minMinutes), WorldClockTokens.Slider.maxMinutes)
    }

    /// Snapshots `autoupdatingCurrent` so a long-lived menu bar session reflects system timezone travel on reopen.
    static func currentSystemTimeZone() -> TimeZone {
        TimeZone(identifier: TimeZone.autoupdatingCurrent.identifier) ?? .autoupdatingCurrent
    }

    /// Initializes the model from `preferences` and resolves the Home city for `homeTimeZone`.
    init(
        preferences: UserDefaults = .standard,
        now: Date = Date(),
        homeTimeZone: TimeZone = WorldClockModel.currentSystemTimeZone()
    ) {
        self.preferences = preferences
        liveDate = now
        self.homeTimeZone = homeTimeZone
        homeCalendar = Self.gregorianCalendar(in: homeTimeZone)

        let savedHomeID = preferences.string(forKey: WorldClockDefaultsKey.homeCity)
        let validHomeID = savedHomeID.flatMap { WorldClockCatalog.isValidCityID($0) ? $0 : nil }
        preferredHomeCityID = validHomeID
        let resolvedHome = WorldClockCatalog.resolveHomeCity(for: homeTimeZone, preferredCityID: validHomeID)
        homeCity = resolvedHome

        let savedCityIDs = preferences.stringArray(forKey: WorldClockDefaultsKey.cities) ?? []
        selectedCities = Self.validatedSelectedCities(from: savedCityIDs, excludingID: resolvedHome.id)
    }

    /// Opens a fresh World Clock session, resetting preview scrubbing, transient search state, and Home resolution.
    func open(now: Date = Date(), timeZone: TimeZone = WorldClockModel.currentSystemTimeZone()) {
        isPresented = true
        liveDate = now
        scrubbedHomeMinutes = nil
        clearSearchState()
        isHomePickerPresented = false
        limitNotice = nil
        homeTimeZone = timeZone
        homeCalendar = Self.gregorianCalendar(in: timeZone)
        homeCity = WorldClockCatalog.resolveHomeCity(for: timeZone, preferredCityID: preferredHomeCityID)
        deduplicateSelectedCitiesAgainstHome()
    }

    /// Marks the session closed and clears transient overlays and notices.
    func close() {
        isPresented = false
        isHomePickerPresented = false
        limitNotice = nil
    }

    /// Closes the model session and notifies the owning controller to dismiss its floating panel.
    func dismiss() {
        close()
        onDismiss?()
    }

    /// Advances the live wall-clock timestamp when minute-aligned timer ticks fire.
    func tickLiveClock(now: Date = Date()) {
        liveDate = now
    }

    /// Enters preview mode at `minutes` (`0...1425`) on the Home calendar day.
    func setSliderMinutes(_ minutes: Int) {
        let clamped = min(max(minutes, WorldClockTokens.Slider.minMinutes), WorldClockTokens.Slider.maxMinutes)
        let wasPreviewing = isPreviewing
        scrubbedHomeMinutes = clamped
        if !wasPreviewing {
            onPreviewStateChanged?()
        }
    }

    /// Exits preview mode and optionally refreshes `liveDate` before resuming live clock ticks.
    func resetToNow(now: Date? = nil) {
        guard isPreviewing else { return }
        if let now {
            liveDate = now
        }
        scrubbedHomeMinutes = nil
        onPreviewStateChanged?()
    }

    /// Pins `city` if it is neither Home nor already pinned and within the 10-city cap.
    @discardableResult
    func addCity(_ city: WorldClockCity) -> Bool {
        guard city.id != homeCity.id else {
            limitNotice = nil
            return false
        }
        guard !selectedCities.contains(where: { $0.id == city.id }) else {
            limitNotice = nil
            return true
        }
        guard selectedCities.count < WorldClockCatalog.maxSelectedCities else {
            limitNotice = WorldClockTokens.Copy.maxCitiesNotice
            return false
        }
        selectedCities.append(city)
        limitNotice = nil
        persistSelectedCities()
        return true
    }

    /// Removes the pinned city matching `id` and updates persisted defaults.
    func removeCity(id: String) {
        let previousCount = selectedCities.count
        selectedCities.removeAll { $0.id == id }
        guard selectedCities.count != previousCount else { return }
        limitNotice = nil
        persistSelectedCities()
    }

    /// Toggles the Home-city chooser popover and clears any active search query so overlays never overlap.
    func toggleHomePicker() {
        isHomePickerPresented.toggle()
        limitNotice = nil
        if isHomePickerPresented {
            clearSearchState()
        }
    }

    /// Dismisses the Home-city chooser popover if currently open.
    func dismissHomePicker() {
        isHomePickerPresented = false
    }

    /// Handles clicking a city on the map: toggles Home picker for Home, removes pinned cities, or adds new ones.
    func toggleMapCity(_ city: WorldClockCity) {
        if city.id == homeCity.id {
            toggleHomePicker()
            return
        }
        isHomePickerPresented = false
        if selectedCities.contains(where: { $0.id == city.id }) {
            removeCity(id: city.id)
        } else {
            _ = addCity(city)
        }
    }

    /// Persists an explicit Home city override when `city` belongs to `homeTimeZone`.
    func setHomeCity(_ city: WorldClockCity) {
        guard city.ianaIdentifier == homeTimeZone.identifier else { return }
        preferredHomeCityID = city.id
        homeCity = city
        preferences.set(city.id, forKey: WorldClockDefaultsKey.homeCity)
        deduplicateSelectedCitiesAgainstHome()
        isHomePickerPresented = false
        limitNotice = nil
    }

    /// Clears the persisted Home city override and falls back to the automatic canonical city.
    func resetHomeCityToAutomatic() {
        preferredHomeCityID = nil
        preferences.removeObject(forKey: WorldClockDefaultsKey.homeCity)
        homeCity = WorldClockCatalog.resolveHomeCity(for: homeTimeZone, preferredCityID: nil)
        deduplicateSelectedCitiesAgainstHome()
        isHomePickerPresented = false
        limitNotice = nil
    }

    /// Updates the search query and refreshes ranked catalog results immediately.
    func setSearchQuery(_ query: String) {
        searchQuery = query
        limitNotice = nil
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            searchResults = []
            selectedSearchIndex = nil
        } else {
            isHomePickerPresented = false
            searchResults = WorldClockCatalog.search(query, limit: WorldClockTokens.Layout.searchResultLimit)
            selectedSearchIndex = searchResults.isEmpty ? nil : 0
        }
    }

    /// Moves the highlighted row inside `searchResults`, clamping cleanly at list boundaries.
    func moveSearchSelection(by delta: Int) {
        guard !searchResults.isEmpty else {
            selectedSearchIndex = nil
            return
        }
        let current = selectedSearchIndex ?? 0
        selectedSearchIndex = min(max(current + delta, 0), searchResults.count - 1)
    }

    /// Highlights a specific row in `searchResults` without confirming it yet.
    func selectSearchIndex(_ index: Int) {
        guard searchResults.indices.contains(index) else { return }
        selectedSearchIndex = index
    }

    /// Confirms the highlighted search result (or a tapped city), adding it and clearing the query.
    func confirmSearchSelection() {
        guard let index = selectedSearchIndex, searchResults.indices.contains(index) else { return }
        confirmSearchCity(searchResults[index])
    }

    /// Confirms an explicit search dropdown city row while preserving any 10-city cap notice.
    func confirmSearchCity(_ city: WorldClockCity) {
        _ = addCity(city)
        clearSearchState()
    }

    /// Dismisses active overlays in priority order (Home picker -> visible search query -> panel),
    /// returning true when Escape was handled.
    @discardableResult
    func handleEscape() -> Bool {
        if isHomePickerPresented {
            isHomePickerPresented = false
            return true
        }
        if isSearchDropdownVisible {
            setSearchQuery("")
            return true
        }
        guard isPresented else { return false }
        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        dismiss()
        return true
    }

    /// Requests keyboard focus in the search field and dismisses the Home picker if open.
    func requestSearchFocus() {
        isHomePickerPresented = false
        searchFocusNonce += 1
    }

    /// Computes locale-respecting time, signed offset, calendar day delta, and TZ abbreviation for `city`.
    func displayedClock(for city: WorldClockCity, locale: Locale, at overrideDate: Date? = nil) -> WorldClockDisplayedClock {
        let targetDate = overrideDate ?? effectiveDate
        // Use the live Home timezone directly for Home so seasonal/fixed fallbacks never skew by an hour.
        let cityTimeZone = (city.id == homeCity.id)
            ? homeTimeZone
            : (WorldClockCatalog.timeZone(for: city.ianaIdentifier) ?? .gmt)

        var style = Date.FormatStyle(
            date: .omitted,
            time: .shortened,
            locale: locale,
            calendar: Self.gregorianCalendarTemplate
        )
        style.timeZone = cityTimeZone
        let formattedTime = style.format(targetDate)

        let offsetLabel = Self.offsetString(
            for: city,
            cityTimeZone: cityTimeZone,
            homeCityID: homeCity.id,
            homeTimeZone: homeTimeZone,
            at: targetDate
        )
        let dayDeltaLabel = Self.dayDeltaString(
            cityTimeZone: cityTimeZone,
            homeTimeZone: homeTimeZone,
            homeCalendar: homeCalendar,
            at: targetDate
        )
        let isDST = cityTimeZone.isDaylightSavingTime(for: targetDate)
        let timeZoneAbbreviation = cityTimeZone.localizedName(
            for: isDST ? .shortDaylightSaving : .shortStandard,
            locale: locale
        ) ?? cityTimeZone.abbreviation(for: targetDate) ?? city.ianaIdentifier

        return WorldClockDisplayedClock(
            formattedTime: formattedTime,
            offsetLabel: offsetLabel,
            dayDeltaLabel: dayDeltaLabel,
            timeZoneAbbreviation: timeZoneAbbreviation
        )
    }

    // MARK: - Helpers

    private func clearSearchState() {
        searchQuery = ""
        searchResults = []
        selectedSearchIndex = nil
    }

    private static func gregorianCalendar(in timeZone: TimeZone) -> Calendar {
        var calendar = gregorianCalendarTemplate
        calendar.timeZone = timeZone
        return calendar
    }

    private func deduplicateSelectedCitiesAgainstHome() {
        let previousCount = selectedCities.count
        selectedCities.removeAll { $0.id == homeCity.id }
        if selectedCities.count != previousCount {
            persistSelectedCities()
        }
    }

    private func persistSelectedCities() {
        preferences.set(selectedCities.map(\.id), forKey: WorldClockDefaultsKey.cities)
    }

    private static func validatedSelectedCities(from ids: [String], excludingID: String) -> [WorldClockCity] {
        var seen = Set<String>([excludingID])
        var result: [WorldClockCity] = []
        result.reserveCapacity(min(ids.count, WorldClockCatalog.maxSelectedCities))
        for id in ids {
            guard result.count < WorldClockCatalog.maxSelectedCities,
                  seen.insert(id).inserted,
                  let city = WorldClockCatalog.city(id: id)
            else { continue }
            result.append(city)
        }
        return result
    }

    /// Resolves `minutes` on the Gregorian calendar day of `reference` in `calendar`, keeping DST gaps
    /// on the same local day without returning nil.
    private static func date(forHomeMinutes minutes: Int, onDayOf reference: Date, in calendar: Calendar) -> Date {
        var components = calendar.dateComponents([.year, .month, .day], from: reference)
        components.hour = minutes / WorldClockTokens.Slider.minutesPerHour
        components.minute = minutes % WorldClockTokens.Slider.minutesPerHour
        components.second = 0
        if let resolved = calendar.date(from: components) {
            return resolved
        }
        let dayStart = calendar.startOfDay(for: reference)
        return dayStart.addingTimeInterval(TimeInterval(minutes) * WorldClockTokens.Timing.secondsPerMinute)
    }

    private static func offsetString(
        for city: WorldClockCity,
        cityTimeZone: TimeZone,
        homeCityID: String,
        homeTimeZone: TimeZone,
        at date: Date
    ) -> String {
        if city.id == homeCityID {
            return WorldClockTokens.Copy.homeBadge
        }
        let deltaSeconds = cityTimeZone.secondsFromGMT(for: date) - homeTimeZone.secondsFromGMT(for: date)
        if deltaSeconds == 0 {
            return WorldClockTokens.Copy.sameOffset
        }
        let sign = deltaSeconds >= 0 ? "+" : "-"
        let totalMinutes = abs(deltaSeconds) / WorldClockTokens.Slider.minutesPerHour
        let hours = totalMinutes / WorldClockTokens.Slider.minutesPerHour
        let minutes = totalMinutes % WorldClockTokens.Slider.minutesPerHour
        if hours > 0, minutes > 0 {
            return "\(sign)\(hours)h \(minutes)m"
        }
        if hours > 0 {
            return "\(sign)\(hours)h"
        }
        return "\(sign)\(minutes)m"
    }

    private static func dayDeltaString(
        cityTimeZone: TimeZone,
        homeTimeZone: TimeZone,
        homeCalendar: Calendar,
        at date: Date
    ) -> String {
        let cityCalendar = cityTimeZone == homeTimeZone ? homeCalendar : gregorianCalendar(in: cityTimeZone)

        let homeYMD = homeCalendar.dateComponents([.year, .month, .day], from: date)
        let cityYMD = cityCalendar.dateComponents([.year, .month, .day], from: date)
        guard let homeMidnight = gregorianUTC.date(from: homeYMD),
              let cityMidnight = gregorianUTC.date(from: cityYMD),
              let days = gregorianUTC.dateComponents([.day], from: homeMidnight, to: cityMidnight).day
        else {
            return WorldClockTokens.Copy.today
        }
        return WorldClockTokens.Copy.dayDeltaLabel(days: days)
    }
}
