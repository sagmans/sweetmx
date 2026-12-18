// Isolated NSApplicationDelegate and controlled Liquid Glass backdrop window for Quick Scratchpad dogfooding.
//
// Runs strictly in `#if DEBUG` without touching global hotkeys, Window Manager, Clipboard Manager,
// `LegacyDataMigration`, `RelaunchHandoff`, `~/Library/Application Support/SweetMX/`, or `UserDefaults.standard`.

#if DEBUG
    import AppKit
    import Darwin
    import Foundation
    import OSLog

    /// Visual backdrop rendered directly behind `ScratchpadPanel` so macOS 26 Liquid Glass composites
    /// deterministically without exposing any live desktop or user windows in dogfood screenshots.
    enum ScratchpadDogfoodBackdrop: String {
        /// Calm dark gradient mimicking a quiet dark wallpaper.
        case cleanDark
        /// Calm light gradient mimicking a quiet light wallpaper.
        case cleanLight
        /// Saturated stripes and text stressing dark-mode Liquid Glass legibility.
        case busyDark
        /// Saturated stripes and text stressing light-mode Liquid Glass legibility.
        case busyLight
    }

    /// Custom backdrop view drawing either calm wallpaper gradients or high-contrast stress patterns.
    final class ScratchpadDogfoodBackdropView: NSView {
        private enum Visual {
            static let gradientAngle: CGFloat = -45
            static let stripeWidth: CGFloat = 28
            static let blockHeight: CGFloat = 34
            static let textFontSize: CGFloat = 14
            static let textOriginOffset: CGFloat = 8
            static let textRowStep: CGFloat = 24
            static let textColStep: CGFloat = 140
            static let busySample = "AaBb 1234 #!@%"

            static let cleanDarkStart = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.16, alpha: 1)
            static let cleanDarkEnd = NSColor(srgbRed: 0.17, green: 0.12, blue: 0.27, alpha: 1)
            static let cleanLightStart = NSColor(srgbRed: 0.87, green: 0.88, blue: 0.95, alpha: 1)
            static let cleanLightEnd = NSColor(srgbRed: 0.96, green: 0.92, blue: 0.97, alpha: 1)
            static let busyDarkSwatches = [
                NSColor(srgbRed: 0.05, green: 0.06, blue: 0.12, alpha: 1),
                NSColor(srgbRed: 0.85, green: 0.25, blue: 0.45, alpha: 1),
                NSColor(srgbRed: 0.12, green: 0.65, blue: 0.72, alpha: 1),
                NSColor(srgbRed: 0.95, green: 0.88, blue: 0.30, alpha: 1),
            ]
            static let busyLightSwatches = [
                NSColor(srgbRed: 0.98, green: 0.98, blue: 1.0, alpha: 1),
                NSColor(srgbRed: 0.15, green: 0.12, blue: 0.35, alpha: 1),
                NSColor(srgbRed: 0.88, green: 0.32, blue: 0.18, alpha: 1),
                NSColor(srgbRed: 0.12, green: 0.55, blue: 0.35, alpha: 1),
            ]
        }

        var style: ScratchpadDogfoodBackdrop = .cleanDark {
            didSet { needsDisplay = true }
        }

        override func draw(_: NSRect) {
            switch style {
            case .cleanDark:
                drawGradient(from: Visual.cleanDarkStart, to: Visual.cleanDarkEnd)
            case .cleanLight:
                drawGradient(from: Visual.cleanLightStart, to: Visual.cleanLightEnd)
            case .busyDark:
                drawBusyPattern(isDark: true)
            case .busyLight:
                drawBusyPattern(isDark: false)
            }
        }

        private func drawGradient(from start: NSColor, to end: NSColor) {
            NSGradient(starting: start, ending: end)?.draw(in: bounds, angle: Visual.gradientAngle)
        }

        private func drawBusyPattern(isDark: Bool) {
            let swatches = isDark ? Visual.busyDarkSwatches : Visual.busyLightSwatches
            var y: CGFloat = 0
            var row = 0
            while y < bounds.height {
                var x: CGFloat = 0
                var col = row
                while x < bounds.width {
                    swatches[col % swatches.count].setFill()
                    NSRect(x: x, y: y, width: Visual.stripeWidth, height: Visual.blockHeight).fill()
                    x += Visual.stripeWidth
                    col += 1
                }
                y += Visual.blockHeight
                row += 1
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: Visual.textFontSize),
                .foregroundColor: isDark ? NSColor.white : NSColor.black,
            ]
            var ty = Visual.textOriginOffset
            while ty < bounds.height {
                var tx = Visual.textOriginOffset
                while tx < bounds.width {
                    (Visual.busySample as NSString).draw(at: NSPoint(x: tx, y: ty), withAttributes: attrs)
                    tx += Visual.textColStep
                }
                ty += Visual.textRowStep
            }
        }
    }

    /// Minimal debug application delegate launching only the isolated Quick Scratchpad dogfood runner.
    final class ScratchpadDogfoodAppDelegate: NSObject, NSApplicationDelegate {
        private static let logCategory = "scratchpad-dogfood"
        private let configuration: ScratchpadDogfoodConfiguration
        private let logger = Logger(subsystem: LogSubsystem.name, category: ScratchpadDogfoodAppDelegate.logCategory)
        private var backdropWindow: NSWindow?
        private var backdropView: ScratchpadDogfoodBackdropView?
        private var runnerTask: Task<Void, Never>?

        init(configuration: ScratchpadDogfoodConfiguration) {
            self.configuration = configuration
            super.init()
        }

        /// Boots an ephemeral defaults suite and Retina-preferred backdrop, then exits with suite status.
        func applicationDidFinishLaunching(_: Notification) {
            logger.info("Starting isolated Quick Scratchpad dogfood run")
            ScratchpadDogfoodFrameRegistry.shared.isEnabled = true

            let suiteName = "com.sagmans.sweetmx.scratchpad-dogfood.\(UUID().uuidString)"
            guard let ephemeralDefaults = UserDefaults(suiteName: suiteName) else {
                logger.error("Failed to create ephemeral UserDefaults suite")
                Darwin.exit(EXIT_FAILURE)
            }

            // Prefer a Retina screen so `@2x` pixel-resolution checks match physical backing scale.
            let targetScreen = NSScreen.screens.first { $0.backingScaleFactor >= ScratchpadDogfoodThreshold.backingScaleMinimum }
                ?? NSScreen.main
                ?? NSScreen.screens.first
            guard let targetScreen else {
                logger.error("No active display available for Quick Scratchpad dogfood run")
                ephemeralDefaults.removePersistentDomain(forName: suiteName)
                Darwin.exit(EXIT_FAILURE)
            }

            let backdrop = makeBackdropWindow(on: targetScreen)
            backdropWindow = backdrop.window
            backdropView = backdrop.view

            let scratchpadURL = configuration.workDir.appendingPathComponent(ScratchpadStore.fileName)
            let store = ScratchpadStore(fileURL: scratchpadURL)
            let model = ScratchpadModel(store: store)
            let controller = ScratchpadController(
                model: model,
                preferences: ephemeralDefaults,
                screenProvider: { targetScreen }
            )

            let harness = ScratchpadDogfoodHarness(
                configuration: configuration,
                controller: controller,
                preferences: ephemeralDefaults,
                screen: targetScreen,
                backdropWindow: backdrop.window,
                backdropView: backdrop.view
            )

            runnerTask = Task { @MainActor in
                let passed = await ScratchpadDogfoodRunner.run(harness: harness)
                controller.panel?.orderOut(nil)
                backdrop.window.orderOut(nil)
                // Clean up the ephemeral defaults domain before terminating so zero plist residue remains.
                ephemeralDefaults.removePersistentDomain(forName: suiteName)
                Darwin.exit(passed ? EXIT_SUCCESS : EXIT_FAILURE)
            }
        }

        private func makeBackdropWindow(on screen: NSScreen) -> (window: NSWindow, view: ScratchpadDogfoodBackdropView) {
            let side = ScratchpadDogfoodThreshold.backdropInitialSide
            let half = side * ScratchpadTokens.Editor.halfFactor
            let initialFrame = NSRect(x: screen.visibleFrame.midX - half, y: screen.visibleFrame.midY - half, width: side, height: side)
            let window = NSWindow(
                contentRect: initialFrame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            // Sit directly beneath `ScratchpadPanel` (`.floating`) so real Liquid Glass samples only our backdrop.
            window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isOpaque = true
            window.hasShadow = false
            window.ignoresMouseEvents = true
            let view = ScratchpadDogfoodBackdropView(frame: NSRect(origin: .zero, size: initialFrame.size))
            view.autoresizingMask = [.width, .height]
            window.contentView = view
            return (window, view)
        }
    }
#endif
