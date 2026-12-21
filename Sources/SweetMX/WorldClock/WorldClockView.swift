// Root SwiftUI view composing the search bar, full-bleed map canvas, dropdown, and slider bar.
//
// Hosts SweetMX's Liquid Glass chrome, supports `launcherSnapshotMode` and `referenceDate` for
// deterministic snapshots, and renders a single local-hour slider with no card grid below the map.

import AppKit
import SwiftUI

/// Root SwiftUI surface hosted inside `WorldClockPanel`.
struct WorldClockView: View {
    @Bindable var model: WorldClockModel

    @FocusState private var isSearchFocused: Bool
    @Environment(\.referenceDate) private var referenceDate
    @Environment(\.locale) private var locale

    private var displayDate: Date {
        model.isPreviewing ? model.effectiveDate : (referenceDate ?? model.effectiveDate)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WorldClockTokens.Layout.cornerRadius)
        let homeClock = model.displayedClock(for: model.homeCity, locale: locale, at: displayDate)

        VStack(spacing: 0) {
            WorldClockTopBar(model: model, homeClock: homeClock, isSearchFocused: $isSearchFocused)
            Divider()
            ZStack(alignment: .topLeading) {
                WorldClockMapView(model: model, displayDate: displayDate)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.isSearchDropdownVisible {
                    WorldClockSearchDropdown(model: model, displayDate: displayDate)
                }
                if let notice = model.limitNotice {
                    WorldClockLimitNoticeBanner(message: notice)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            WorldClockBottomBar(model: model, homeClock: homeClock)
        }
        .frame(width: WorldClockTokens.Layout.panelSize.width, height: WorldClockTokens.Layout.panelSize.height)
        .panelGlassSurface(
            in: shape,
            scrimOpacity: WorldClockTokens.Palette.surfaceScrimOpacity,
            increasedScrimOpacity: WorldClockTokens.Palette.increasedSurfaceScrimOpacity,
            borderTint: WorldClockTokens.Palette.borderTint
        )
        .panelPresentation(isPresented: model.isPresented)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(WorldClockTokens.Identifier.window)
        .onAppear { isSearchFocused = true }
        .onChange(of: model.isPresented) { _, presented in
            if presented {
                isSearchFocused = true
            }
        }
        .onChange(of: model.searchFocusNonce) { _, _ in
            isSearchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is WorldClockPanel {
                isSearchFocused = true
            }
        }
    }
}
