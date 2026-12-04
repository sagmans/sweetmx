import AppKit

let app = NSApplication.shared

// Hide dock icon (LSUIElement behavior)
NSApp.setActivationPolicy(.accessory)

#if DEBUG
    if let dogfoodConfig = ScratchpadDogfoodRunner.Configuration.fromEnvironment() {
        let dogfoodDelegate = ScratchpadDogfoodAppDelegate(configuration: dogfoodConfig)
        app.delegate = dogfoodDelegate
        app.run()
    } else {
        let appDelegate = AppDelegate()
        app.delegate = appDelegate
        app.run()
    }
#else
    let appDelegate = AppDelegate()
    app.delegate = appDelegate
    app.run()
#endif
