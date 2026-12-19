// Development tool: runs out-of-process with AppKit only so live checks and the window timing gate
// treat its windows like any third-party app's and never move a window that holds someone's work.
// It is never copied into `SweetMX.app` (`make bundle` refuses a bundle that holds it).
//
// The process starts as an accessory by default so it has no Dock icon and never steals focus;
// modes that require key events, pasting, or native full-screen transitions promote it to regular.

import AppKit

/// The whole command line in one place, so the usage text and the parser cannot drift apart.
private struct Invocation {
    static let toolName = "wm-windows"
    static let usage = "usage: \(toolName) [--count <1-\(Limit.windows)>] [--fixed <0-\(Limit.windows)>] [--min-width <points>] "
        + "[--save-dialog <seconds>] [--record-keys <path>] [--editable] [--fullscreen] [--no-focused-ui] [--lifetime <seconds>]"

    /// Bounds keeping CLI typos from exhausting the screen or leaving stale helper processes alive.
    enum Limit {
        /// More windows than any check opens; it only stops a typing mistake from filling the screen.
        static let windows = 40
        /// Accepted minimum-width constraints in points.
        static let minimumWidth = 100.0 ... 4000.0
        /// Self-termination bounds in seconds so failed runs cannot linger indefinitely.
        static let lifetime = 1.0 ... 3600.0
        /// Accepted delay before presenting the synthetic Save panel, in seconds.
        static let dialogDelay = 0.0 ... 60.0
    }

    /// Resizable windows, the kind a window manager tiles.
    var count = 3
    /// Windows that cannot change size, which a window manager must leave floating.
    var fixed = 0
    /// The first resizable window accepts no width below this, so a check can see the layout
    /// give way to a window's own limit.
    var minimumWidth: Double?
    /// A Save dialog of the system opens after this long, as a window of its own. A window
    /// manager must leave it floating and keep the layout as it is.
    var saveDialogDelay: Double?
    /// When set, focuses the first window and logs every local key-down received to this file so
    /// a live check can prove that keys reach apps when the window manager is off.
    var recordKeysPath: String?
    /// When set, runs as a regular app whose resizable windows host editable text views with an
    /// Edit menu so live checks can paste clips into a specific zoomed window.
    var editable = false
    /// When set, enables native macOS full-screen collection behavior on resizable windows and handles
    /// `SIGUSR2` to toggle native full screen on the middle tracked window (index `count / 2` across
    /// all opened windows, including any fixed windows appended after resizable ones).
    var allowFullScreen = false
    /// When set, suppresses `AXFocusedUIElement` to replicate Chromium/Electron apps whose lazy
    /// accessibility tree is inactive, causing system-wide `kAXFocusedApplicationAttribute` to
    /// return `kAXErrorNoValue`.
    var noFocusedUI = false
    /// The process ends by itself after this long, so a check that fails half way cannot leave
    /// windows on the screen for good.
    var lifetime = 300.0

    /// Anything but a known form is nil and fails with the usage text.
    static func parse(_ arguments: [String]) -> Invocation? {
        var invocation = Invocation()
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            switch flag {
            case "--editable":
                invocation.editable = true
            case "--fullscreen":
                invocation.allowFullScreen = true
            case "--no-focused-ui":
                invocation.noFocusedUI = true
            default:
                guard let value = rest.popFirst(), invocation.applyOption(flag, value: value) else { return nil }
            }
        }
        return invocation
    }

    /// Applies one flag-value pair, rejecting unknown or out-of-range options so bad invocations fail closed.
    private mutating func applyOption(_ flag: String, value: String) -> Bool {
        switch flag {
        case "--count":
            guard let count = Int(value), (1 ... Limit.windows).contains(count) else { return false }
            self.count = count
        case "--fixed":
            guard let fixed = Int(value), (0 ... Limit.windows).contains(fixed) else { return false }
            self.fixed = fixed
        case "--min-width":
            guard let width = Double(value), Limit.minimumWidth.contains(width) else { return false }
            minimumWidth = width
        case "--save-dialog":
            guard let seconds = Double(value), Limit.dialogDelay.contains(seconds) else { return false }
            saveDialogDelay = seconds
        case "--record-keys":
            guard !value.isEmpty else { return false }
            recordKeysPath = value
        case "--lifetime":
            guard let seconds = Double(value), Limit.lifetime.contains(seconds) else { return false }
            lifetime = seconds
        default:
            return false
        }
        return true
    }
}

/// Opens the test windows, coordinates signal-driven mutations, and reports readiness on stdout.
@MainActor
private final class WindowHost: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// Visual and stdout-protocol constants shared between window creation and live-check scripts.
    private enum Design {
        /// Default resizable window size, distinct from `fixedSize` so tiling changes stay obvious.
        static let size = NSSize(width: 420, height: 300)
        /// Smaller than `size`, so a tiled frame of that size shows that the window did not move.
        static let fixedSize = NSSize(width: 300, height: 200)
        /// Starting anchor keeping cascaded title bars visible before tiling runs.
        static let origin = NSPoint(x: 160, y: 220)
        /// Each window opens a little further along, so all title bars can be seen before tiling.
        static let cascade: CGFloat = 28
        /// Large centered index label so screenshots remain legible when scaled down.
        static let labelSize: CGFloat = 96
        /// Title prefix distinguishing resizable windows that the manager is expected to tile.
        static let titlePrefix = "wm-window-"
        /// Title prefix distinguishing fixed-size windows that the manager must leave floating.
        static let fixedTitlePrefix = "wm-fixed-"
        /// One line on standard output when every window is on the screen, with the process ID
        /// that a check passes on as its scope.
        static let readyPrefix = "ready "
        /// A different color for each window, so a screenshot shows which window is where.
        static let colors: [NSColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemTeal, .systemPink, .systemIndigo, .systemBrown]
    }

    private let invocation: Invocation
    /// Retained references keeping all created windows alive under `isReleasedWhenClosed = false`.
    private var windows: [NSWindow] = []
    /// Retained panel so the asynchronous Save dialog stays open after `openSaveDialog()` returns.
    private lazy var savePanel = NSSavePanel()
    /// Retained local event monitor keeping key-down recording active for the process lifetime.
    private var keyMonitor: Any?
    /// Retained GCD source dispatching `SIGUSR1` on the main queue to open another window.
    private var openSignal: DispatchSourceSignal?
    /// Retained GCD source dispatching `SIGUSR2` on the main queue to toggle native full screen.
    private var fullScreenSignal: DispatchSourceSignal?
    /// Tracks an in-flight native full-screen animation so a `SIGUSR2` received mid-transition is
    /// deferred until AppKit finishes entering or exiting rather than being silently ignored.
    private var isTransitioningFullScreen = false
    /// Records a single `SIGUSR2` received mid-animation so completion replays it once.
    private var pendingFullScreenToggle = false

    init(invocation: Invocation) {
        self.invocation = invocation
    }

    /// Creates initial windows, installs signal handlers before advertising `ready`, and arms the lifetime fuse.
    func applicationDidFinishLaunching(_: Notification) {
        if invocation.editable {
            installEditMenu()
        }
        for index in 0 ..< invocation.count {
            // The window with a smallest width opens at that width: a window below its own
            // limit grows at the first resize, and no check could then get its first frame back.
            let limited = index == 0 ? invocation.minimumWidth : nil
            let size = NSSize(width: max(Design.size.width, limited ?? 0), height: Design.size.height)
            let window = open(title: Design.titlePrefix, size: size, style: [.titled, .closable, .resizable, .miniaturizable], editable: invocation.editable)
            if let width = limited {
                window.contentMinSize = NSSize(width: width, height: Design.fixedSize.height)
            }
        }
        for _ in 0 ..< invocation.fixed {
            _ = open(title: Design.fixedTitlePrefix, size: Design.fixedSize, style: [.titled, .closable], editable: false)
        }
        if let logPath = invocation.recordKeysPath {
            installKeyRecorder(atPath: logPath)
        } else if invocation.editable || invocation.allowFullScreen {
            activateRegularApp()
        }
        installOpenWindowSignal()
        if invocation.allowFullScreen {
            installFullScreenSignal()
        }
        FileHandle.standardOutput.write(Data("\(Design.readyPrefix)\(ProcessInfo.processInfo.processIdentifier)\n".utf8))
        // Hard safety fuse: exit directly so an aborted caller cannot leave orphan windows on screen.
        Timer.scheduledTimer(withTimeInterval: invocation.lifetime, repeats: false) { _ in exit(EXIT_SUCCESS) }
        if let delay = invocation.saveDialogDelay {
            Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.openSaveDialog() }
            }
        }
    }

    /// Opens one additional resizable window on SIGUSR1 so live checks can create windows while
    /// zoomed or inside an empty workspace cell without launching a new unscoped process.
    private func installOpenWindowSignal() {
        // Ignore the default signal disposition so GCD receives `SIGUSR1` instead of terminating the helper.
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.openAdditionalWindow() }
        }
        source.resume()
        openSignal = source
    }

    /// Toggles macOS native full screen on the middle tracked window (`windows.count / 2`) on `SIGUSR2`
    /// so live checks can prove full-screen leave and return-to-slot deterministically.
    private func installFullScreenSignal() {
        // Ignore the default signal disposition so GCD receives `SIGUSR2` instead of terminating the helper.
        signal(SIGUSR2, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.toggleMiddleWindowFullScreen() }
        }
        source.resume()
        fullScreenSignal = source
    }

    /// Activates and toggles native full screen on the middle window, deferring if AppKit is animating.
    private func toggleMiddleWindowFullScreen() {
        guard !windows.isEmpty else { return }
        if isTransitioningFullScreen {
            pendingFullScreenToggle = true
            return
        }
        let targetIndex = min(windows.count / 2, windows.count - 1)
        let target = windows[targetIndex]
        NSApp.activate()
        target.makeKeyAndOrderFront(nil)
        target.toggleFullScreen(nil)
    }

    func windowWillEnterFullScreen(_: Notification) {
        isTransitioningFullScreen = true
    }

    func windowDidEnterFullScreen(_: Notification) {
        completeFullScreenTransition()
    }

    func windowWillExitFullScreen(_: Notification) {
        isTransitioningFullScreen = true
    }

    func windowDidExitFullScreen(_: Notification) {
        completeFullScreenTransition()
    }

    /// Clears transition and deferred-toggle flags so a refused enter cannot loop indefinitely.
    func windowDidFailToEnterFullScreen(_: NSWindow) {
        isTransitioningFullScreen = false
        pendingFullScreenToggle = false
    }

    /// Clears transition and deferred-toggle flags so a refused exit cannot loop indefinitely.
    func windowDidFailToExitFullScreen(_: NSWindow) {
        isTransitioningFullScreen = false
        pendingFullScreenToggle = false
    }

    /// Replays a deferred `SIGUSR2` on the next main-queue turn so AppKit finishes unwinding first.
    private func completeFullScreenTransition() {
        isTransitioningFullScreen = false
        guard pendingFullScreenToggle else { return }
        pendingFullScreenToggle = false
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.toggleMiddleWindowFullScreen() }
        }
    }

    /// Adds a resizable window up to `Invocation.Limit.windows`, focusing it only in editable mode for paste checks.
    private func openAdditionalWindow() {
        guard windows.count < Invocation.Limit.windows else { return }
        let window = open(
            title: Design.titlePrefix,
            size: Design.size,
            style: [.titled, .closable, .resizable, .miniaturizable],
            editable: invocation.editable
        )
        if invocation.editable {
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Standard Edit menu so Cmd+V routes to the active `NSTextView` during clipboard paste checks.
    private func installEditMenu() {
        let mainMenu = NSMenu()
        let editContainer = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editContainer.submenu = editMenu
        mainMenu.addItem(editContainer)
        NSApp.mainMenu = mainMenu
    }

    /// Promotes the helper to a regular app and focuses its first window for keyboard/paste checks.
    private func activateRegularApp() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        windows.first?.makeKeyAndOrderFront(nil)
    }

    /// Logs local key-down events as `keyCode:modifiers` lines to prove keys reach apps when WM is off.
    private func installKeyRecorder(atPath path: String) {
        FileManager.default.createFile(atPath: path, contents: Data())
        let url = URL(fileURLWithPath: path)
        activateRegularApp()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift]).rawValue
            let line = "\(event.keyCode):\(flags)\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            }
            // Consume the event after recording so responders without text input do not trigger default handling.
            return nil
        }
    }

    /// Presents an unattached Save dialog so live checks can confirm system dialogs float untouched.
    private func openSaveDialog() {
        // Kept, or the dialog closes when this method returns.
        savePanel.begin { _ in }
        savePanel.orderFrontRegardless()
    }

    /// Creates and tracks one numbered test window, opting into native full-screen delegation only when requested.
    private func open(title: String, size: NSSize, style: NSWindow.StyleMask, editable: Bool) -> NSWindow {
        let index = windows.count
        let offset = CGFloat(index) * Design.cascade
        let origin = NSPoint(x: Design.origin.x + offset, y: Design.origin.y + offset)
        let window = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: style, backing: .buffered, defer: false)
        // Only resizable windows participate in native primary full screen and need transition callbacks.
        if invocation.allowFullScreen, style.contains(.resizable) {
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.delegate = self
        }
        window.title = "\(title)\(index + 1)"
        // The host keeps each window in `windows`; AppKit must not free one a second time on close.
        window.isReleasedWhenClosed = false
        window.backgroundColor = Design.colors[index % Design.colors.count]
        if editable {
            let textView = NSTextView(frame: NSRect(origin: .zero, size: size))
            textView.isEditable = true
            textView.isSelectable = true
            textView.isRichText = false
            textView.autoresizingMask = [.width, .height]
            window.contentView = textView
            window.initialFirstResponder = textView
            window.makeFirstResponder(textView)
        } else if let content = window.contentView {
            let label = NSTextField(labelWithString: "\(index + 1)")
            label.font = .boldSystemFont(ofSize: Design.labelSize)
            label.textColor = .white
            label.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
        }
        // Not `makeKeyAndOrderFront`: a check must never take the keyboard from the person at the Mac.
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }
}

/// Simulates Chromium/Electron apps before lazy accessibility activation, where AppKit reports
/// no focused UI element and macOS returns `kAXErrorNoValue` for `AXFocusedApplication`.
@MainActor
private final class NoFocusedUIApplication: NSApplication {
    override var accessibilityFocusedUIElement: Any? {
        nil
    }
}

guard let invocation = Invocation.parse(Array(CommandLine.arguments.dropFirst())) else {
    FileHandle.standardError.write(Data("\(Invocation.usage)\n".utf8))
    exit(EX_USAGE)
}

let application: NSApplication = invocation.noFocusedUI ? NoFocusedUIApplication.shared : NSApplication.shared
private let host = WindowHost(invocation: invocation)
application.delegate = host
application.setActivationPolicy(.accessory)
application.run()
