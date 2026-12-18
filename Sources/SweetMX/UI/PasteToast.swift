// Non-activating floating toast notification for clipboard copy/paste feedback.
//
// Displays confirmations, guidance, and failures above the destination app without stealing focus
// or interrupting typing, and announces messages explicitly for VoiceOver.

import AppKit
import SwiftUI

/// What a paste notice tells the user. Drives the icon, its color and how long the notice stays, because
/// a plain confirmation needs a glance while guidance and failures ask the user to act.
enum PasteToastKind {
    /// Brief success notice when a clip is copied or pasted.
    case confirmation
    /// Longer actionable notice such as permission or fallback instructions.
    case guidance
    /// Longer error notice when copying or pasting fails.
    case failure

    /// Short for confirmations so they never linger over the destination app; longer when the user has to
    /// read an instruction before it disappears.
    var lifetime: Duration {
        switch self {
        case .confirmation: PasteToastMetrics.confirmationLifetime
        case .guidance, .failure: PasteToastMetrics.actionLifetime
        }
    }

    var symbol: String {
        switch self {
        case .confirmation: "checkmark.circle.fill"
        case .guidance: "info.circle.fill"
        case .failure: "exclamationmark.triangle.fill"
        }
    }

    /// Success follows the launcher accent ink (the readable mark variant) so it reads as part of the app;
    /// the others use the palette's attention colors so they stand out from a routine confirmation.
    var color: Color {
        switch self {
        case .confirmation: DesignTokens.Palette.appInk
        case .guidance: DesignTokens.Palette.warning
        case .failure: DesignTokens.Palette.error
        }
    }
}

/// Sizes and times of the paste notice; named so the panel and the view agree.
enum PasteToastMetrics {
    /// One second is enough to confirm a copy; longer would linger over the app the user returned to.
    static let confirmationLifetime = Duration.seconds(1)
    /// Two seconds keep the long permission text readable, since the user must act on it.
    static let actionLifetime = Duration.seconds(2)
    /// Caps the width so the longest guidance wraps instead of spanning the screen.
    static let maxTextWidth: CGFloat = 420
    static let horizontalPadding: CGFloat = 18
    static let verticalPadding: CGFloat = 11
    static let iconSpacing: CGFloat = 9
    /// Fade-out time in seconds; the panel stays ordered in until it finishes.
    static let fadeOut = DesignTokens.Motion.closeDuration
}

/// Observable state the AppKit panel updates, so the SwiftUI view can animate its own fade.
@Observable
final class PasteToastState {
    var message = ""
    var kind = PasteToastKind.confirmation
    var visible = false
    /// Bumped once per shown confirmation. The bounce keys on it, not on visibility, so hiding never
    /// bounces and two notices in a row both bounce.
    var bounces = 0
}

/// The notice itself: a glass capsule in the launcher's violet family. It sits in a panel that never takes
/// focus, so it has no interactive parts.
struct PasteToastView: View {
    let state: PasteToastState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: PasteToastMetrics.iconSpacing) {
            Image(systemName: state.kind.symbol)
                .foregroundStyle(state.kind.color)
                // A bounce on the checkmark confirms the copy; Reduce Motion pins the value so it never bounces.
                .symbolEffect(.bounce, value: reduceMotion ? 0 : state.bounces)
                .font(DesignTokens.Typography.toast)
                .accessibilityHidden(true)
            Text(state.message)
                .font(DesignTokens.Typography.toast)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: PasteToastMetrics.maxTextWidth, alignment: .leading)
                // Full height keeps wrapped text from being truncated.
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, PasteToastMetrics.horizontalPadding)
        .padding(.vertical, PasteToastMetrics.verticalPadding)
        .fixedSize()
        .background { surface }
        .opacity(state.visible ? 1 : 0)
        .animation(fade, value: state.visible)
        .accessibilityElement(children: .combine)
    }

    /// Reduce Transparency swaps the glass for the solid violet surface, since glass would still show what
    /// is behind it.
    @ViewBuilder private var surface: some View {
        if reduceTransparency {
            Capsule().fill(DesignTokens.Palette.surfaceTint)
        } else {
            Color.clear.launcherGlass(
                .regular.tint(DesignTokens.Palette.surfaceTint.opacity(DesignTokens.Palette.surfaceTintOpacity)),
                in: Capsule()
            )
        }
    }

    private var fade: Animation? {
        DesignTokens.motion(
            state.visible ? DesignTokens.Motion.open : .easeOut(duration: PasteToastMetrics.fadeOut),
            reduceMotion: reduceMotion
        )
    }
}

/// Hosts `PasteToastView` in a floating non-activating panel so copy/paste confirmations, guidance,
/// and failure notices stay visible without stealing focus from the destination app.
final class ClipboardPasteFeedback {
    private static let bottomInset: CGFloat = 32
    private let state = PasteToastState()
    private let host: NSHostingView<PasteToastView>
    private let panel = NSPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    private var dismissal: Task<Void, Never>?

    init() {
        host = NSHostingView(rootView: PasteToastView(state: state))
        panel.level = .floating
        // Pass clicks straight through so the toast never blocks the destination app.
        panel.ignoresMouseEvents = true
        // Keep the toast visible after the launcher panel closes or deactivates.
        panel.hidesOnDeactivate = false
        // The glass capsule is not rectangular, so a window shadow or background would show square corners.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.contentView = host
    }

    func show(_ message: String, kind: PasteToastKind) {
        hide()
        guard let frame = NSScreen.main?.visibleFrame else { return }
        state.message = message
        state.kind = kind

        // The panel must fit the wrapped text. The observed message reaches the view only on its next
        // update, so layout is forced first; otherwise the previous message's size would be measured.
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + Self.bottomInset))

        panel.orderFrontRegardless()
        state.visible = true
        if kind == .confirmation {
            state.bounces &+= 1
        }

        // VoiceOver users get no focus change from a non-activating panel, so the notice is announced.
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )

        dismissal = Task { @MainActor [weak self] in
            // Cancellation is the normal way out (a newer notice or `hide()`), so the sleep's error carries
            // nothing to log; the guard below stops the fade.
            try? await Task.sleep(for: kind.lifetime)
            guard !Task.isCancelled else { return }
            await self?.fadeOut()
        }
    }

    /// Fades first so the notice never vanishes abruptly, then removes the panel once the fade is done.
    private func fadeOut() async {
        state.visible = false
        // Cancelled only when a new notice takes over, which the guard below handles.
        try? await Task.sleep(for: .seconds(PasteToastMetrics.fadeOut))
        guard !Task.isCancelled, !state.visible else { return }
        panel.orderOut(nil)
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        state.visible = false
        panel.orderOut(nil)
    }
}
