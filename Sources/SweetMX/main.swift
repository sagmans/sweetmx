import AppKit

let app = NSApplication.shared

// Hide dock icon (LSUIElement behavior)
NSApp.setActivationPolicy(.accessory)

let delegate: NSApplicationDelegate
#if DEBUG
    switch ScratchpadDogfoodRunner.Configuration.fromEnvironment() {
    case .inactive:
        delegate = AppDelegate()
    case let .run(configuration):
        delegate = ScratchpadDogfoodAppDelegate(configuration: configuration)
    case let .invalid(reason):
        ScratchpadDogfoodRunner.logConfigurationError(reason)
        Darwin.exit(EXIT_FAILURE)
    }
#else
    delegate = AppDelegate()
#endif

app.delegate = delegate
app.run()
