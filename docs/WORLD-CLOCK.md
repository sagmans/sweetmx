# World Clock

World Clock is a floating Liquid Glass day/night world map and timezone
comparison panel with live solar daylight shading, pinned city readouts, and an
interactive local-hour preview slider.

## Opening and Panel Behavior

- **Toggle shortcut:** Press `Cmd+Opt+,` (startup fallback `Cmd+F4`,
  configurable under **Global Shortcuts → World Clock** in the SweetMX menu), or
  choose **World Clock** beneath **Quick Scratchpad** in the SweetMX menu bar
  menu.
- **Placement and size:** Opens lazily (`AppDelegate.ensureWorldClockController()`)
  as a fixed-size `760 × 440 pt` (`WorldClockTokens.Layout.panelSize`),
  borderless `.nonactivatingPanel` (`WorldClockPanel` subclassing shared
  `FloatingPanel` in `Sources/SweetMX/UI/FloatingPanel.swift`) centered
  horizontally on `NSScreen.activeUnderPointer`'s `visibleFrame` with its top
  edge at `DesignTokens.Layout.verticalAnchor` (`1/3` down from
  `visibleFrame.maxY`, clamped inside `visibleFrame`). Floats across Spaces and
  full-screen apps without activating SweetMX (`level = .floating`,
  `canBecomeKey = true`, `canBecomeMain = false`), and can be dragged via
  `WindowDragHandle` on the top or bottom bar.
- **Dismissal:** Click outside (`windowDidResignKey(_:)`), click the `×` close
  button (`SweetMXWorldClockClose`), press the toggle shortcut again, or press
  `Esc`. `WorldClockModel.handleEscape()` dismisses in three priority layers:
  1. Inline Home-city chooser (`isHomePickerPresented`)
  2. Active search query (`searchQuery`)
  3. Floating panel (`close()` + `onDismiss?()`)

  `WorldClockPanel` defers `Esc` in `sendEvent(_:)` and shared
  `FloatingPanel.cancelOperation(_:)` whenever
  `(firstResponder as? NSTextView)?.hasMarkedText() == true` so active IME text
  composition is never interrupted, and guards `⌘F` in
  `performKeyEquivalent(with:)` on `!hasActiveMarkedText()`. During the close fade
  (`NSPanel.closeFadeDuration()`, `0.12 s` or `0.10 s` under Reduce Motion),
  `WorldClockController.hide()` stops the live ticker (`minuteTickerID`),
  triggers `scheduleCloseFadeIfVisible(...)`, and cancels any pending fade cleanly
  via `cancelCloseFade()` if toggled open again.

## Day/Night World Map and Pin Controls

- **Cropped equirectangular vector map:** `WorldClockProjection` linearly maps
  longitude `[-180°, +180°]` and latitude `[-82°, +84°]`
  (`defaultMinLatitude = -82.0`, `defaultMaxLatitude = 84.0`) onto flipped
  canvas coordinates (`y = 0` north, `y = size.height` south). Cropping at
  `-82°` shows Antarctica without polar distortion while `+84°` preserves
  northern Greenland and Ellesmere Island.
  `WorldClockMapData.makeLandPath(in:projection:)` renders `128` Natural Earth
  rings (`5,001` vertices, including inland sea cutouts such as the Caspian
  Sea) and caches the projected `CGPath` per canvas size in `LandPathCache`.
- **Two-hour longitude meridians:** `projection.meridianXPositions(in:)` draws
  `11` vertical `30°` (`2`-hour) graticule lines from `-150°` through `+150°`.
- **Solar terminator:** `SolarTerminator` computes solar declination and
  subsolar longitude using J2000.0 USNO/NOAA low-precision orbital approximations
  (including the equation of time), samples `181` points across `[-180°, +180°]`
  (`WorldClockTokens.Map.terminatorSamples`), guards the vertical equinox
  singularity (`abs(declinationDegrees) < 1e-4`, splitting the `180°` daylight
  window across the antimeridian when needed), and flips polar daylight closure
  on `isNorthernSummer` (`declinationDegrees >= 0`). `WorldClockMapView` clips
  brighter daylight ocean and land fills to the illuminated hemisphere and
  strokes a three-layer twilight terminator (`8 pt` glow, `3 pt` halo, `1.25 pt`
  core stroke).
- **Home and pinned city pins:** Displays the warm amber **Home** pin
  (`homePinPriority = 100`) plus up to `10` pinned `City, Country` locations
  (`WorldClockCatalog.maxSelectedCities = 10`, `selectedPinPriority = 10`).
  Attempting to pin an 11th city refuses and shows `"Maximum of 10 cities
  pinned. Remove one to add another."` (`WorldClockTokens.Copy.maxCitiesNotice`).
  `WorldClockPinLayout.layout(...)` places pills deterministically inside map
  bounds (`8 pt` inset, `9 pt` anchor-dot clearance) across cardinal positions,
  `16`-angle expanding radial rings (`18` rings, `10 pt` step), and a grid
  fallback, adding leader lines (`needsLeaderLine`) when displacement exceeds
  dot clearance by more than `2 pt`.
- **Readouts and pointer actions:** Each pill shows city name, locale
  12h/24h time (`Date.FormatStyle(date: .omitted, time: .shortened)`), country,
  signed offset vs Home (`Home`, `Same`, or signed `±Xh` / `±Xh Ym` covering
  half-hour and 45-minute zones such as `+2h 30m` and `+2h 45m`), and calendar
  day delta (`Today`, `Yesterday`, `Tomorrow`, or `±Nd`; `Today` is omitted on
  pills and kept in VoiceOver labels). Hovering a pill expands its subtitle with
  the live timezone abbreviation and shows a circular `×` remove pill button for
  non-Home pins. Moving the pointer within `24 pt`
  (`WorldClockTokens.Map.hoverHitRadius`) of any catalog city away from placed
  pills previews it in a bottom capsule; clicking toggles pinned state (or
  toggles the Home-city chooser for Home). Hover tracking runs through
  `MapHoverTrackingOverlay` (`NSTrackingArea` `.activeAlways`) inside
  `WorldClockMapInteractiveOverlay`, keeping pointer updates isolated from
  heavy backdrop/terminator geometry and deterministic pill sizing in
  `WorldClockCityPinView`.

## Inline Search and Home City Override

- **Catalog search:** Typing in the search field queries
  `WorldClockCatalog.search(_:limit:)` (up to `12` results,
  `WorldClockTokens.Layout.searchResultLimit`) with locale-independent
  (`en_US_POSIX`) case and diacritic folding (plus `ı`→`i`, `ł`→`l`, `ø`→`o`,
  `đ`→`d`) across:
  - City name (exact, prefix, word prefix, substring, and
    `FuzzyMatcher.matchWithIndicesUTF8` for queries of `>= 2` characters)
  - Country name and ISO 3166-1 alpha-2 country code (`US`, `TR`, `JP`)
  - Search aliases (airport codes, alternate names, and regional abbreviations
    such as `NYC`, `SF`, `Bay Area`, `İstanbul`, `Türkiye`)
  - IANA timezone identifier (`_` folded to space, e.g., `Europe/Istanbul`)
  - Live and static timezone abbreviations (`PT`, `PST`, `PDT`, `EST`, `CET`,
    `TRT`, `UTC`, plus `GMT±N` mapped to `UTC±N`); searching `UTC` surfaces
    year-round UTC+0 cities (such as `Reykjavik` and `Accra`) plus `London`
    (explicitly aliased with `UTC`)
- **Keyboard navigation:** Opening the panel or pressing `Cmd+F` focuses the
  search field (`searchFocusNonce`) and closes the Home-city chooser if open.
  While the search dropdown has results, `↑`/`↓` move the highlight
  (`moveSearchSelection(by:)`) and `Return`/`Enter` confirm and pin the
  highlighted city (`confirmSearchSelection()`). When inactive, arrows and
  `Return` pass through normally. Standard `EditingShortcut` chords
  (`Cmd+A/C/V/X/Z/Shift+Z`) work in the search field.
- **Home city override and travel fallback:** Clicking the Home pin, Home anchor
  dot, or Home label in the bottom slider bar opens the inline **Home City**
  chooser (`WorldClockTokens.Identifier.homePicker`), listing curated cities
  sharing the snapshotted `TimeZone.autoupdatingCurrent.identifier` (canonical
  city first, e.g., `Istanbul`, `Bursa`, `Ankara`, `Izmir`). Choosing
  `Bursa, Turkey` instead of `Istanbul, Turkey` stores `bursa` in
  `WorldClock.homeCity`, promotes it to Home, and deduplicates it from
  `selectedCities`. Opening the Home picker (`toggleHomePicker()`) clears any
  open search query and opening a search closes the Home picker so overlays
  never overlap. **Reset to Automatic** clears
  `WorldClock.homeCity` and reverts to the zone's canonical city. When you
  travel to a different timezone,
  `WorldClockCatalog.resolveHomeCity(for:preferredCityID:)` switches Home to
  the new zone's canonical city (or matched IANA zone / offset fallback)
  whenever `preferredCityID`'s IANA identifier differs from the snapshotted
  Home timezone, preserving `WorldClock.homeCity` on disk so returning restores
  your choice.

## Reference Time Slider

- **Single local-hour slider:** Spans `00:00`–`23:45` (`0...1425` minutes in
  `15`-minute steps, `WorldClockTokens.Slider`) in the bottom bar.
- **Live Now and Preview mode:** Reopening always clears `scrubbedHomeMinutes`,
  snaps the slider to the nearest `15`-minute step of live `Now` in
  `homeTimeZone`, and shows a green **Live** badge (`Live · <time> <TZ>`).
  Scrubbing enters preview mode (`setSliderMinutes(_:)`), updating the solar
  terminator and all pinned cities in real time, switching the badge to amber
  **Preview**, and revealing a **Now** reset button
  (`WorldClockTokens.Identifier.resetNow`) in the top bar. Clicking **Now**
  (`resetToNow(now: Date())`) returns to live time immediately; closing and
  reopening always resets to Live Now.
- **DST spring-forward safety:** `WorldClockModel.date(forHomeMinutes:onDayOf:in:)`
  falls back to `startOfDay + minutes` when a scrubbed local minute lands inside
  a spring-forward gap so preview scrubbing never drops a valid instant.

## Shortcuts, Storage, and Privacy

- **Zero network and zero Location Services:** Never imports `CoreLocation`,
  prompts for Location Services, or makes network requests at runtime; Home
  resolution relies strictly on the snapshotted `TimeZone.autoupdatingCurrent`
  and bundled offline data.
- **Zero idle background timers:** Runs no background timer or task when closed.
  Only while `model.isPresented && !model.isPreviewing` does
  `WorldClockController` schedule a single minute-aligned `Task`
  (`secondsUntilNextMinute(from:)`, waking `0.02 s` past the minute boundary with
  a `0.05 s` minimum delay), cancelling immediately on preview scrub or hide.
- **Persistence and validation:** Stores `GlobalShortcut.worldClock`
  (`HotkeyManager.preferenceKey(for: .worldClock)`) alongside
  `WorldClock.cities` and `WorldClock.homeCity` (`WorldClockDefaultsKey`) in
  `UserDefaults` (`com.sagmans.sweetmx`), mirrored to
  `~/Library/Application Support/SweetMX/app-settings.json` (`<= 64 KiB`, `0700`
  dir, `0600` file via `WMPlatform.PrivateFileStore`). Both
  `AppSettingsSnapshot` and `AppSettingsReconciler` reject invalid slug formats
  (`a-z`, `0-9`, `-`, length `1...64`, no leading/trailing/consecutive hyphens)
  or IDs absent from `WorldClockCatalog`, enforce unique `WorldClock.cities` up
  to `10` entries, and keep all four global launcher shortcuts pairwise distinct
  while sharing `ReservedShortcut` conflict checks with the Window Manager.

## Offline Data Provenance and Maintainer Invariants

- **Offline data generator (`scripts/generate-world-clock-data.py`):** Python
  `>= 3.11` stdlib-only generator reading `scripts/world-clock-cities.txt`
  (`319` curated cities) and rebuilding `WorldClockMapPayload.swift` and
  `WorldClockCatalogData.swift`:
  - `Sources/SweetMX/WorldClock/WorldClockMapData.swift` and
    `WorldClockMapPayload.swift`: Public Domain Natural Earth `110m` `v5.1.2`
    (`ne_110m_land.geojson`, SHA-256 verified over HTTPS with `--fetch` and
    redirect disabled using a `30 s` timeout and `8 MiB` cap, or read from a
    local regular non-symlink file via `--land-geojson`), quantized to `0.01°`
    and packed as Base64 zigzag delta varints in `StaticString` (`128` rings,
    `5,001` vertices) decoded with bounded `UInt64` reads.
  - `Sources/SweetMX/WorldClock/WorldClockCatalogData.swift`: macOS IANA
    `/usr/share/zoneinfo/zone.tab` (opened with `O_NOFOLLOW`) plus
    `LEGACY_TIMEZONE_LINKS` and `scripts/world-clock-cities.txt` (`319` curated
    cities and `260` `#IANA` seasonal/fixed zone fallbacks) packed into a
    pipe-delimited `StaticString` consumed lazily once by
    `WorldClockCityCatalog.swift`.
- **Layering and actor isolation:** Under `SweetMX`'s
  `.defaultIsolation(MainActor.self)`, pure math and data types
  (`WorldClockProjection`, `WorldClockMapData`, `WorldClockMapPayload`,
  `SolarTerminator`, `WorldClockCity`, `WorldClockCatalog`,
  `WorldClockCatalogData`, `WorldClockPinLayout`) are explicitly `nonisolated`
  (`Sendable` where instantiated) beneath `@MainActor` `WorldClockTokens`,
  `WorldClockModel`, `WorldClockPanel`, `WorldClockController`,
  `WorldClockMapView` (`WorldClockCityPinView`, `WorldClockMapOverlays`,
  `MapHoverTrackingOverlay`), and `WorldClockView` (`WorldClockChromeViews`) in
  an acyclic intra-target file DAG. `WorldClockCityCatalog` owns
  `WorldClockDefaultsKey` and `isValidCityID(_:)` strictly below both
  `AppSettingsSnapshot` and `WorldClockModel`.
- **Verification suites:**
  - `WorldClockMathTests` (`Tests/SweetMXTests/WorldClockMathTests.swift`):
    projection round-trips/meridians, land rings/Antarctica/Caspian hole, solar
    position/equinox/antimeridian polarity, catalog slug/offset checks, every
    `TimeZone.knownTimeZoneIdentifiers` resolution, search ranking, and crowded
    Europe/US pin placement.
  - `WorldClockModelTests` (`Tests/SweetMXTests/WorldClockModelTests.swift`):
    live vs scrubbed instants, DST spring-forward resolution, locale 12h/24h
    formatting, half/45-minute offsets, day deltas, travel-safe Home override,
    `10`-city cap, search, and layered `Esc`.
  - `WorldClockPanelKeyRoutingTests`
    (`Tests/SweetMXTests/WorldClockPanelKeyRoutingTests.swift`): `Esc` layering,
    IME `hasMarkedText()` deferral, `↑`/`↓`/`⏎` routing, `⌘F`,
    `EditingShortcut` dispatch, and rapid toggle mid-close-fade restoration.
  - `WorldClockSnapshotTests`
    (`Tests/SweetMXTests/WorldClockSnapshotTests.swift`): Dark and Light
    snapshot regressions (`testSnapshotHomeOnly`,
    `testSnapshotSelectedGlobalCitiesLive`, `testSnapshotScrubbedPreviewMode`,
    `testSnapshotSearchDropdownOpen`).
