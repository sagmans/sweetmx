// swift-tools-version: 6.2
// SwiftPM package manifest defining the SweetMX app, WM libraries, dev tools, and test suites.
import PackageDescription

/// Every target uses the Swift 6 language mode: the tools version above makes it the default, so
/// no target names it.
let package = Package(
    name: "SweetMX",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .executable(name: "SweetMX", targets: ["SweetMX"]),
    ],
    dependencies: [
        // Reference PNG snapshot assertions guard launcher and uninstall sheet layouts from unintended drift.
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.19.6"),
    ],
    targets: [
        .executableTarget(
            name: "SweetMX",
            dependencies: ["WMCore", "WMPlatform", "WMControl"],
            path: "Sources/SweetMX",
            swiftSettings: [
                // App shell, UI, and models are main-actor-bound; default isolation catches cross-actor races at compile time.
                .defaultIsolation(MainActor.self),
            ]
        ),
        // The window manager model: state, reducer and layout math. It imports Foundation only, so
        // `wm-sim` can check every layout rule with no real window and no permission.
        .target(
            name: "WMCore",
            path: "Sources/WMCore"
        ),
        // Real windows, keys and touches. Apart from WMCore so the model never links AppKit, and
        // without default main-actor isolation: Accessibility calls must run off the main actor,
        // so a hung app cannot freeze app search or the clipboard history.
        .target(
            name: "WMPlatform",
            dependencies: ["WMCore"],
            path: "Sources/WMPlatform"
        ),
        // The two ends of the control socket share this: where it is and how a request looks.
        // Every line of it is for debug builds, so in the release app it is an empty module.
        .target(
            name: "WMControl",
            path: "Sources/WMControl"
        ),
        // Development tools, not products: `make bundle` copies only the SweetMX executable and
        // refuses a bundle that holds anything else, so neither tool can ship.
        .executableTarget(
            name: "wm-sim",
            dependencies: ["WMCore"],
            path: "Sources/wm-sim"
        ),
        // No WMCore dependency on purpose: the control client speaks to the app over a socket and
        // must not be able to run the model, or reach a window, by itself.
        .executableTarget(
            name: "wmctl",
            dependencies: ["WMControl"],
            path: "Sources/wmctl"
        ),
        // Opens plain test windows in a process of its own, so the live checks and the timing gate
        // never move a window that holds someone's work. AppKit only: it knows nothing of the
        // window manager, which must treat its windows as it treats any other app's.
        .executableTarget(
            name: "wm-windows",
            path: "Sources/wm-windows"
        ),
        .testTarget(
            name: "SweetMXTests",
            dependencies: [
                "SweetMX",
                "WMPlatform",
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            path: "Tests/SweetMXTests",
            // No default main-actor isolation here: XCTestCase initializers are nonisolated, so
            // test classes opt in with an explicit @MainActor instead.
            exclude: ["__Snapshots__"]
        ),
        // The performance gate. Its own target so `swift test` (debug) keeps the functional suite
        // fast, and `make benchmark` can build this one with optimizations, as the shipped app is.
        .testTarget(
            name: "SweetMXBenchmarks",
            // `wm-windows` is here so the timing of real windows always finds the helper it starts.
            dependencies: ["SweetMX", "WMCore", "WMPlatform", "wm-windows"],
            path: "Tests/SweetMXBenchmarks"
        ),
    ]
)
