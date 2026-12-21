// Shared launcher copy, layout geometry, color palette, and motion tokens.
//
// Lives beneath both models and views so sizes, timing, and user-facing strings stay synchronized
// across the app shell and SwiftUI surface without cross-module duplication.

import AppKit
import Foundation
import SwiftUI

/// Single home for values shared by the launcher's models and SwiftUI views, so copy and
/// timing cannot drift between them. Caseless on purpose: it is a namespace for the token groups below.
enum DesignTokens {
    /// Compile-time sRGB + alpha channel tuple with zero runtime metadata overhead.
    typealias RGBA = (CGFloat, CGFloat, CGFloat, CGFloat)
    /// Appearance-paired sRGB + alpha swatch consumed by `DesignTokens.Palette.dynamicNSColor(_:)`.
    typealias DynamicRGBA = (light: RGBA, dark: RGBA)
    /// User-facing strings. Kept byte-for-byte stable (typographic apostrophes and ellipsis included)
    /// because users and tests rely on the exact wording.
    enum Copy {
        static let emptyApps = "No apps found"
        static let emptyClipMatches = "No matching clips"
        static let emptyHistory = "Clipboard history is empty"
        static let copyClip = "Copy to Clipboard"
        static let deleteClip = "Delete Clip"
        // The menu advertises the panel shortcut without registering a competing binding for every row.
        static let deleteClipMenu = "Delete Clip… (⌘D)"
        static let deleteClipTitle = "Delete this clip?"
        static let deleteClipExplanation = "Press Escape to keep this clip. Deleting it leaves your current clipboard available."
        static let clearHistoryMenu = "Clear History…"
        static let clearHistoryButton = "Clear History"
        static let cancel = "Cancel"
        static let clearHistoryTitle = "Clear clipboard history?"
        static let clearHistoryExplanation = "This removes saved clips from SweetMX. Your current clipboard stays available."
        static let removalFailed = "Couldn’t remove saved clips. Try again."
        static let pauseCapture = "Pause Capture"
        static let resumeCapture = "Resume Capture"
        static let capturePausedHelp = "Capture is paused. Resume to save new copies."
        static let captureActiveHelp = "Pause saving new clipboard copies."
        static let accessPrompt = "If macOS asks, allow clipboard access to save new copies."
        static let accessDenied = "Clipboard access blocked. Allow SweetMX in System Settings to resume capture."
        static let appMissing = "App was moved or removed. Search again for its new location."
        static let launchFailed = "Couldn’t open this app. Try opening it in Finder."
        static let launchTimedOut = "The app hasn’t opened yet. Try again or open it in Finder."
        static let searchApplicationsPlaceholder = "Search applications..."
        static let searchClipboardPlaceholder = "Search clipboard history..."
    }

    /// Durations shared across window and views so launch feedback stays consistent.
    enum Timing {
        /// How long a launch may stay pending before the user sees a timeout message.
        static let launchTimeout: Duration = .seconds(10)
    }

    /// Geometry of the launcher panel and its rows. One home keeps the panel,
    /// the list and the preview agreeing on sizes instead of each view guessing its own.
    enum Layout {
        /// Panel size while searching apps; narrower because there is no preview pane.
        static let appPanelSize = CGSize(width: 680, height: 440)
        /// Panel size in clipboard mode; wider to make room for the preview next to the list.
        static let clipPanelSize = CGSize(width: 760, height: 440)
        /// Width of the clip list, so the preview takes whatever the wider panel adds.
        static let clipListWidth: CGFloat = 300
        /// Longest side, in points, an image can take in the preview: the pane is what the clipboard panel
        /// leaves beside the list. An upper bound that ignores the pane's padding and header, so preview
        /// images decoded no larger than this stay sharp without holding pixels the pane cannot show.
        static let previewLongSide = max(clipPanelSize.width - clipListWidth, clipPanelSize.height)
        /// Corner radius of the glass panel; the content must be clipped to the same value.
        static let cornerRadius: CGFloat = 26
        /// Height of one result row, large enough for a comfortable pointer target.
        static let rowHeight: CGFloat = 48
        /// Side of the app icon and kind badge in a row.
        static let iconSize: CGFloat = 32
        /// Height of the footer that carries status and key hints.
        static let footerHeight: CGFloat = 30
        /// Fraction of the screen height, measured from the top, where the panel's top edge sits. A
        /// third up keeps the panel in the eye line without covering the menu bar.
        static let verticalAnchor: CGFloat = 1.0 / 3.0
    }

    /// Colors for tint, highlight and clip kinds. Semantic names let a theme
    /// change happen here without touching views.
    enum Palette {
        /// Accent fill of apps mode: the deep violet behind the bonbon in the app icon (dark value; the
        /// icon generator's `Palette.fill` holds the same color, change both together), so the
        /// launcher reads as part of the icon instead of borrowing the user's system accent. Used only for
        /// fills (selection capsule, hairline); in dark mode it is too dark for marks, see `appInk`. The
        /// light value is a lighter violet, because black row text must keep 4.5:1 on the capsule even at
        /// the Increase Contrast strength.
        static let appTint = dynamicColor(light: (0.42, 0.36, 0.62), dark: (0.243, 0.204, 0.353))
        /// Accent fill of clipboard mode: a plum partner of the violet, close enough to belong to the
        /// family yet distinct enough that the two modes are told apart at a glance.
        static let clipTint = dynamicColor(light: (0.54, 0.36, 0.56), dark: (0.333, 0.204, 0.345))
        /// Foreground marks of apps mode (caret, mode symbol, toast check). The deep fill reaches only
        /// 1.5:1 on the dark surface, so dark mode uses a lavender of the same hue that clears 3:1; light
        /// mode keeps the deep violet, which reads as a mark there.
        static let appInk = dynamicColor(light: (0.30, 0.25, 0.47), dark: (0.78, 0.72, 0.98))
        /// Foreground marks of clipboard mode, for the same reason as `appInk`.
        static let clipInk = dynamicColor(light: (0.42, 0.25, 0.44), dark: (0.90, 0.70, 0.92))
        /// Lavender-white (light) or ink-violet (dark) wash over the body glass; a calm base that matches
        /// the violet accents.
        static let surfaceTint = dynamicColor(light: (0.94, 0.92, 0.97), dark: (0.10, 0.09, 0.13))
        /// Match characters on rows that are not selected; dark enough (light) or bright enough (dark) to
        /// reach 4.5:1 against the violet surface where the plain accent would not.
        static let matchText = dynamicColor(light: (0.36, 0.25, 0.58), dark: (0.80, 0.74, 1.00))
        /// Strength of the violet wash over the glass; low enough that the material still shows through.
        static let surfaceTintOpacity: Double = 0.45
        /// Strength of the mode accent on the panel's hairline border; subtle so it signals the mode
        /// without competing with the content.
        static let accentHairlineOpacity: Double = 0.35
        /// Strength of the mode accent in the selection capsule; below full so text on it stays readable.
        static let selectionTintOpacity: Double = 0.55
        /// Strength of the highlight behind matched characters in the preview pane.
        static let matchUnderlayOpacity: Double = 0.18
        /// Color for guidance that needs attention but is not a failure.
        static let warning: Color = .orange
        /// Color for failures.
        static let error: Color = .red

        /// Palette colors are opaque: any transparency would let the host's backdrop leak into the references.
        private static let fixedAlpha: CGFloat = 1

        /// Dynamic appearance-aware sRGB `NSColor` so AppKit and SwiftUI surfaces stay display-profile independent.
        ///
        /// Kept out-of-line so multi-swatch palettes share one closure factory instead of duplicating
        /// per-call-site bridging thunks across the release binary.
        @inline(never)
        static func dynamicNSColor(_ swatch: DesignTokens.DynamicRGBA) -> NSColor {
            NSColor(name: nil) { appearance in
                // Include high-contrast aqua variants so Increase Contrast keeps the matching light/dark swatch.
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua])
                    .map { $0 == .darkAqua || $0 == .accessibilityHighContrastDarkAqua } ?? false
                let value = isDark ? swatch.dark : swatch.light
                return NSColor(srgbRed: value.0, green: value.1, blue: value.2, alpha: value.3)
            }
        }

        /// Dynamic appearance-aware sRGB `Color` matching display-profile-independent RGBA swatches.
        static func dynamicColor(_ swatch: DesignTokens.DynamicRGBA) -> Color {
            Color(nsColor: dynamicNSColor(swatch))
        }

        /// A color that resolves to one of two fixed opaque sRGB values by appearance, so snapshots stay stable
        /// and the palette does not depend on the display profile.
        static func dynamicColor(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
            dynamicColor((light: (light.0, light.1, light.2, fixedAlpha), dark: (dark.0, dark.1, dark.2, fixedAlpha)))
        }

        /// Badge color per clip kind. The switch has no default so a new kind fails to compile here
        /// instead of silently getting a wrong color.
        static func badge(for kind: ClipKind) -> Color {
            switch kind {
            case .text: .gray
            case .link: .blue
            case .code: .purple
            case .color: .pink
            case .image: .green
            case .file: .teal
            }
        }
    }

    /// Animation timing and travel. Springs are `Animation` values and plain
    /// durations are `Double` seconds because SwiftUI animations take seconds; distances are points.
    enum Motion {
        /// Spring for presenting the panel and morphing it between modes. Kept as a `Spring` so the shell
        /// can read how long the morph takes to settle.
        static let openSpring = Spring(response: 0.32, dampingRatio: 0.82)
        /// The same spring as an animation, for views.
        static let open = Animation.spring(openSpring)
        /// Scale the panel starts from when opening, so it grows into place.
        static let openScale: CGFloat = 0.96
        /// Fade-out time in seconds; short so dismissal never feels like a wait.
        static let closeDuration = 0.12
        /// Scale the panel shrinks to when closing.
        static let closeScale: CGFloat = 0.98
        /// Spring for moving the selection highlight.
        static let selection = Animation.spring(response: 0.22, dampingFraction: 0.86)
        /// Cross-fade time in seconds when the preview changes.
        static let previewFade = 0.14
        /// Delay in seconds between rows appearing, to suggest order without slowing the list.
        static let rowStagger = 0.012
        /// Rows beyond this count appear together, so long lists do not take long to settle.
        static let rowStaggerLimit = 8
        /// Distance in points a row rises while appearing.
        static let rowRise: CGFloat = 4
        /// Duration in seconds of one row's rise; short so the last staggered row still lands quickly.
        static let rowRiseDuration = 0.18
        /// Distance in points an error message rises while appearing.
        static let errorRise: CGFloat = 6
        /// Sideways distance in points of the search bar shake after a failed launch.
        static let shakeDistance: CGFloat = 8
        /// Time in seconds of one shake step; three quick steps read as "no" without delaying typing.
        static let shakeStep = 0.06
        /// Fade time in seconds that replaces motion when the user asks for reduced motion.
        static let reducedFade = 0.1
    }

    /// Picks the animation to use, because users who reduce motion must get a plain fade instead of
    /// springs and travel. Returns the animation unchanged otherwise.
    static func motion(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? .easeInOut(duration: Motion.reducedFade) : animation
    }

    /// The same rule for transitions, so travel and scale in an insertion or removal also become a plain
    /// fade, and no view has to branch on the setting itself.
    static func motion(_ transition: AnyTransition, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? AnyTransition.opacity.animation(.easeInOut(duration: Motion.reducedFade)) : transition
    }
}
