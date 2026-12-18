// Selection memos, scroll follower, selectable row wrapper, and section grouping for `ResultsList`.
//
// Isolates per-row selection reads and synchronous caption memoization so moving the highlight
// invalidates only the entering and leaving rows while avoiding blank-header layout jumps.

import SwiftUI

/// A row value paired with its list position, which selection, pointer handling and the spoken
/// "n of N" all need.
struct IndexedRow<Row: Identifiable>: Identifiable {
    let index: Int
    let row: Row

    var id: Row.ID {
        row.id
    }
}

/// Pairs rows with their positions once per published result set instead of on every list redraw.
///
/// A plain class held in view state, so storing the result while a body runs triggers no update. The
/// generation is the model's `rowsGeneration`, which changes exactly when the rows are replaced.
final class IndexedRowsMemo<Row: Identifiable> {
    private var generation: Int?
    private var cached: [IndexedRow<Row>] = []

    /// Returns the cached pairs while `generation` is unchanged, so redraws between publishes share one array.
    func rows(_ source: [Row], generation: Int) -> [IndexedRow<Row>] {
        if generation != self.generation {
            cached = source.enumerated().map { IndexedRow(index: $0.offset, row: $0.element) }
            self.generation = generation
        }
        return cached
    }
}

/// Caches section captions per published result set without triggering extra SwiftUI update passes.
///
/// Computed synchronously during `body` instead of in `.onChange`, because deferring the rebuild left
/// captions blank for one frame whenever `rowsGeneration` bumped, causing the list to jump up and back down.
final class SectionHeadersMemo {
    /// Captures every input that can change a result set's captions.
    struct Key: Equatable {
        let mode: SearchMode
        let generation: Int
        let showsSections: Bool
        let referenceDate: Date?
        let timeZone: TimeZone
        let calendarIdentifier: Calendar.Identifier
    }

    private var key: Key?
    private var cached: [String?] = []

    /// Most recently computed captions, for scroll helpers running outside `body`.
    var current: [String?] {
        cached
    }

    /// One pass over the rows per result set, with one calendar and one "now", so every caption in the
    /// set agrees on what today is. Buckets count calendar days while a row's relative time counts elapsed
    /// time, so "13 hr. ago" can sit under "Yesterday"; both are true, and the panel is short-lived, so
    /// neither is re-rendered as the clock moves.
    func headers(
        for key: Key,
        apps: [AppRowData],
        clips: [ClipRowData],
        calendar: Calendar
    ) -> [String?] {
        if key != self.key {
            if !key.showsSections {
                cached = []
            } else {
                switch key.mode {
                case .applications:
                    cached = ListSections.appHeaders(for: apps)
                case .clipboard:
                    var zoned = calendar
                    zoned.timeZone = key.timeZone
                    cached = ListSections.clipHeaders(for: clips, now: key.referenceDate ?? Date(), calendar: zoned)
                }
            }
            self.key = key
        }
        return cached
    }
}

/// Scrolls the list when `LauncherModel.selection` moves.
///
/// A separate view because a view that reads the selection is re-evaluated on every change of it; with
/// the read here, a selection move re-evaluates this empty view and the two affected rows, and the list
/// that builds every row is left alone.
struct SelectionFollower: View {
    let model: LauncherModel
    /// Brings the newly selected position into view; nil means focus went back to the search field.
    let onMove: (Int?) -> Void

    var body: some View {
        Color.clear
            .onChange(of: model.selection) { _, new in
                onMove(new)
            }
            .accessibilityHidden(true)
    }
}

/// Draws the glass selection capsule behind one row and handles pointer selection and activation.
///
/// It reads only its own flag, so a selection move invalidates the row that loses the capsule and the
/// row that gains it, and `matchedGeometryEffect` still glides the capsule between them.
struct SelectableRow<Content: View>: View {
    let flag: RowSelectionFlag
    let selectionFlags: RowSelectionFlags
    let style: SelectionStyle
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onActivate: () -> Void
    /// Draws the row; receives whether it is selected, because row text changes contrast on the capsule.
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        let isSelected = flag.isSelected
        let capsuleAnimation = selectionFlags.shouldAnimate ? style.animation : nil
        content(isSelected)
            .background {
                // Scope selection animation strictly to the capsule so text labels (such as relative timestamps)
                // never cross-fade over themselves, and skip motion on list deletions so the highlight snaps.
                ZStack {
                    if isSelected {
                        Color.clear
                            .launcherGlass(.regular.tint(style.tint.opacity(style.opacity)).interactive(), in: .capsule, snapshotFill: DesignTokens.Palette.snapshotSelection)
                            .matchedGeometryEffect(id: DesignTokens.Glass.selectionID, in: namespace)
                    }
                }
                .animation(capsuleAnimation, value: isSelected)
            }
            // Expand tap hit-testing across empty trailing row space, not just rendered glyphs.
            .contentShape(Rectangle())
            // With a double-tap gesture present, the single tap waits for the double tap to fail, so selection
            // lands after the system double-click interval; registering the double tap first keeps both working.
            .onTapGesture(count: DesignTokens.Metrics.activationClickCount, perform: onActivate)
            .onTapGesture(perform: onSelect)
            // Ignore child accessibility nodes so VoiceOver speaks `ResultsList`'s composed label once per row.
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Look of the selection capsule, resolved once by the list from its environment and shared by every row.
struct SelectionStyle {
    let tint: Color
    let opacity: Double
    let animation: Animation?
}

/// Which captioned group a row falls in on an empty query, so long lists read in chunks the user knows:
/// when they copied something, or whether they opened an app lately.
///
/// Pure functions of row data, kept apart from the views so grouping can never touch selection indices:
/// a header is drawn between rows and is not a row. Each function handles a whole list in one pass, so
/// the list derives its captions once per result set instead of per row on every redraw.
enum ListSections {
    /// Day bucket of a clip, newest first. Three buckets are enough because history is mostly recent and
    /// older clips are found by search, not by scrolling.
    private enum DayBucket {
        case today
        case yesterday
        case earlier

        /// `yesterday` is computed once by the caller, so a long list does not redo calendar math per row.
        init(_ date: Date, now: Date, yesterday: Date?, calendar: Calendar) {
            if calendar.isDate(date, inSameDayAs: now) {
                self = .today
            } else if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) {
                self = .yesterday
            } else {
                self = .earlier
            }
        }

        var title: String {
            switch self {
            case .today: DesignTokens.Copy.today
            case .yesterday: DesignTokens.Copy.yesterday
            case .earlier: DesignTokens.Copy.earlier
            }
        }
    }

    /// Caption to draw above each app row, or nil where the row continues the previous group.
    static func appHeaders(for rows: [AppRowData]) -> [String?] {
        headers(for: rows.map { $0.isRecent ? DesignTokens.Copy.recent : DesignTokens.Copy.applications })
    }

    /// Caption to draw above each clip row, or nil where the row continues the previous group.
    static func clipHeaders(for rows: [ClipRowData], now: Date, calendar: Calendar) -> [String?] {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        return headers(for: rows.map { DayBucket($0.timestamp, now: now, yesterday: yesterday, calendar: calendar).title })
    }

    /// A caption appears only where its group starts, since repeating it on every row would be noise.
    private static func headers(for titles: [String]) -> [String?] {
        titles.indices.map { index in
            index > 0 && titles[index - 1] == titles[index] ? nil : titles[index]
        }
    }
}
