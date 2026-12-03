// Base NSTextView that tags copies and cuts with SweetMX's bundle identifier.
//
// Non-activating panels never pull SweetMX to the front, so without declaring `.clipSource`
// Clipboard History would credit copies and cuts to whichever application sits behind the panel.
// Shared by `PreviewTextView` and `ScratchpadTextView` so both follow one clipboard attribution rule.

import AppKit

/// `NSTextView` subclass that stamps `.clipSource` with SweetMX's bundle ID on copy and cut.
class ClipboardSourceTextView: NSTextView {
    override func copy(_ sender: Any?) {
        tagClipboardSourceAfter { super.copy(sender) }
    }

    override func cut(_ sender: Any?) {
        tagClipboardSourceAfter { super.cut(sender) }
    }

    private func tagClipboardSourceAfter(_ action: () -> Void) {
        let pasteboard = NSPasteboard.general
        let before = pasteboard.changeCount
        action()
        // An empty selection copies nothing; tagging then would relabel another app's clip.
        guard pasteboard.changeCount != before, let ownBundleID = Bundle.main.bundleIdentifier else { return }
        pasteboard.addTypes([.clipSource], owner: nil)
        pasteboard.setString(ownBundleID, forType: .clipSource)
    }
}
