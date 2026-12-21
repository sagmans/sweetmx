// Shared environment entries, Liquid Glass wrappers, button styling, and panel transitions.
//
// Centralizes `launcherSnapshotMode` substitutions so snapshot tests replace live backdrop sampling
// uniformly across every panel, button, and selection capsule.

import AppKit
import SwiftUI

/// Process-wide fallbacks for views that were not given caches. Held once, because a default built
/// inside the environment entry would be a new object on every read and invalidate dependents.
private enum DefaultCaches {
    static let appIcons = AppIconCache(loader: SystemAppIconProvider())
    static let clipImages = ClipboardImageCache()
}

extension EnvironmentValues {
    /// Replaces every glass surface with a fixed, opaque background.
    ///
    /// Exists for ASG-1279: glass samples what is behind it and follows the display profile, so the color
    /// profile of a snapshot changed from machine to machine and the references never matched. Only tests
    /// set it; it defaults to false, so production always draws glass.
    @Entry var launcherSnapshotMode = false
    /// App icons, injected so previews and tests can supply a synchronous provider instead of the
    /// workspace. The default is the production provider, so a view that forgets to inject still works.
    @Entry var appIcons = DefaultCaches.appIcons
    /// Decoded clip images, shared by rows and the preview so each image is decoded once.
    @Entry var clipImages = DefaultCaches.clipImages
    /// Fixed "now" for relative times and day sections. nil in the app, which uses the real time; tests set
    /// it so references do not depend on the day they run.
    @Entry var referenceDate: Date?
}

/// Draws a glass surface, or the fixed snapshot background when `launcherSnapshotMode` is on.
///
/// One modifier for all surfaces so the snapshot swap cannot be forgotten on a new one.
private struct GlassSurface<S: Shape>: ViewModifier {
    let glass: Glass
    let shape: S
    /// Fixed fill used instead of the glass in snapshot mode; selection capsules pass a stronger one so
    /// the highlight stays visible in the references.
    let snapshotFill: Color

    @Environment(\.launcherSnapshotMode) private var snapshotMode

    func body(content: Content) -> some View {
        if snapshotMode {
            content.background(snapshotFill, in: shape)
        } else {
            content.glassEffect(glass, in: shape)
        }
    }
}

/// The glass button style of the launcher's own controls (the pause control, the clipboard prompt and
/// the uninstall sheets), or a plain bordered one in snapshot mode where glass would sample whatever is
/// behind the test window.
/// One style, so every button on the launcher panel reads alike.
private struct LauncherButtonStyle: ViewModifier {
    /// The filled style, for the one action a prompt is about.
    let prominent: Bool
    @Environment(\.launcherSnapshotMode) private var snapshotMode

    func body(content: Content) -> some View {
        switch (prominent, snapshotMode) {
        case (true, false): content.buttonStyle(.glassProminent)
        case (false, false): content.buttonStyle(.glass)
        case (true, true): content.buttonStyle(.borderedProminent)
        case (false, true): content.buttonStyle(.bordered)
        }
    }
}

/// Shared open/close spring-scale and opacity state machine for floating SweetMX panels.
///
/// Keeps a cancellable open animation task so rapid show-then-hide toggles can never settle back
/// into the visible phase, and renders immediately in snapshot mode.
private struct PanelPresentationModifier: ViewModifier {
    let isPresented: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.launcherSnapshotMode) private var snapshotMode
    @State private var phase = Phase.leaving
    @State private var openTask: Task<Void, Never>?

    /// Lifecycle phases separating the unscaled initial frame from the animated open and close states.
    private enum Phase {
        /// Initial scale/opacity before the spring commits so opening never starts already full size.
        case entering
        case shown
        case leaving
    }

    private var displayedPhase: Phase {
        snapshotMode ? .shown : phase
    }

    private var scale: CGFloat {
        // Reduce Motion replaces scale travel with a pure opacity fade.
        guard !reduceMotion else { return 1 }
        return switch displayedPhase {
        case .entering: DesignTokens.Motion.openScale
        case .shown: 1
        case .leaving: DesignTokens.Motion.closeScale
        }
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale, anchor: .top)
            .opacity(displayedPhase == .shown ? 1 : 0)
            .onChange(of: isPresented, initial: true) { _, presented in
                present(presented)
            }
            .onDisappear {
                openTask?.cancel()
                openTask = nil
            }
    }

    private func present(_ presented: Bool) {
        openTask?.cancel()
        openTask = nil
        if presented {
            phase = .entering
            // Yield one main-actor turn so SwiftUI commits `.entering` before animating to `.shown`.
            openTask = Task { @MainActor in
                guard !Task.isCancelled else { return }
                withAnimation(DesignTokens.motion(DesignTokens.Motion.open, reduceMotion: reduceMotion)) {
                    phase = .shown
                }
                openTask = nil
            }
        } else {
            withAnimation(DesignTokens.motion(DesignTokens.Motion.close, reduceMotion: reduceMotion)) {
                phase = .leaving
            }
        }
    }
}

/// Transparent AppKit drag surface backing floating borderless SweetMX panel bars.
struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context _: Context) -> DragSurfaceView {
        DragSurfaceView()
    }

    func updateNSView(_: DragSurfaceView, context _: Context) {}

    /// AppKit view enabling first-click drag without stealing activation from the foreground app.
    final class DragSurfaceView: NSView {
        /// Lets users drag a non-activating floating panel on the first press without focusing it first.
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// Applies Liquid Glass with a calm readability scrim, or a solid surface under Reduce Transparency.
private struct PanelGlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let scrimOpacity: Double

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(DesignTokens.Palette.surfaceTint)
        } else {
            content
                .background(DesignTokens.Palette.surfaceTint.opacity(scrimOpacity))
                .launcherGlass(
                    .regular.tint(DesignTokens.Palette.surfaceTint.opacity(DesignTokens.Palette.surfaceTintOpacity)),
                    in: shape
                )
        }
    }
}

/// Applies a frosted overlay card surface that swaps cleanly to opaque fills in snapshot or Reduce Transparency mode.
private struct OverlayCardSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let fill: Color
    let borderColor: Color
    let increasedBorderColor: Color

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorContrast

    private var activeBorderColor: Color {
        colorContrast == .increased ? increasedBorderColor : borderColor
    }

    func body(content: Content) -> some View {
        let base = content
            .background(fill, in: shape)
            .overlay {
                shape
                    .strokeBorder(activeBorderColor, lineWidth: DesignTokens.Metrics.hairline)
                    .allowsHitTesting(false)
            }
        if reduceTransparency {
            base
        } else {
            // Preserve the card's own opaque background under `launcherSnapshotMode` instead of overwriting it.
            base.launcherGlass(.regular, in: shape, snapshotFill: .clear)
        }
    }
}

extension View {
    /// Glass in `shape`, swapped for `snapshotFill` when the environment asks for stable snapshots.
    func launcherGlass(
        _ glass: Glass = .regular,
        in shape: some Shape,
        snapshotFill: Color = DesignTokens.Palette.snapshotSurface
    ) -> some View {
        modifier(GlassSurface(glass: glass, shape: shape, snapshotFill: snapshotFill))
    }

    /// The launcher's button style; see `LauncherButtonStyle`.
    func launcherButtonStyle(prominent: Bool = false) -> some View {
        modifier(LauncherButtonStyle(prominent: prominent))
    }

    /// Applies SweetMX's shared reduce-motion-aware panel open/close scale and opacity transitions.
    func panelPresentation(isPresented: Bool) -> some View {
        modifier(PanelPresentationModifier(isPresented: isPresented))
    }

    /// Applies SweetMX's floating-panel Liquid Glass backdrop with adaptive readability scrimming.
    func panelGlassSurface(in shape: some Shape, scrimOpacity: Double) -> some View {
        modifier(PanelGlassSurface(shape: shape, scrimOpacity: scrimOpacity))
    }

    /// Applies SweetMX's frosted overlay card surface with contrast-aware hairline borders.
    func overlayCardSurface(
        in shape: some InsettableShape,
        fill: Color,
        borderColor: Color,
        increasedBorderColor: Color
    ) -> some View {
        modifier(OverlayCardSurface(
            shape: shape,
            fill: fill,
            borderColor: borderColor,
            increasedBorderColor: increasedBorderColor
        ))
    }
}
