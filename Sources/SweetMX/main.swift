// Process entry point for the SweetMX menu bar app.
//
// Configures accessory activation before entering the AppKit run loop and, in DEBUG builds,
// diverts launches with dogfood environment variables into `ScratchpadDogfoodAppDelegate`.

import AppKit

let app = NSApplication.shared

// Keep SweetMX out of the Dock and app switcher even in unbundled runs that lack Info.plist's LSUIElement.
NSApp.setActivationPolicy(.accessory)

let delegate: NSApplicationDelegate
#if DEBUG
    switch ScratchpadDogfoodRunner.Configuration.fromEnvironment() {
    case .inactive:
        delegate = AppDelegate()
    case let .run(configuration):
        delegate = ScratchpadDogfoodAppDelegate(configuration: configuration)
    case let .invalid(reason):
        // Fail fast so a misconfigured dogfood run never silently starts the regular launcher app.
        ScratchpadDogfoodRunner.logConfigurationError(reason)
        Darwin.exit(EXIT_FAILURE)
    }
#else
    delegate = AppDelegate()
#endif

app.delegate = delegate
app.run()
