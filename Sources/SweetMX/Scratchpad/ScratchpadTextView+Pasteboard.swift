// Fail-closed plain-UTF-8 pasteboard and drag-and-drop boundary for `ScratchpadTextView`.
//
// Isolates every clipboard export, paste sanitization, and drag-type registration override into
// one auditable security file so untrusted HTML, RTF/RTFD, attachments, fonts, or file flavors
// never enter `NSTextStorage` and hidden `0.001pt` Markdown syntax markers never leak as RTF.

import AppKit

extension ScratchpadTextView {
    /// Exports only plain UTF-8 Markdown on copy, cut, and drag so hidden `0.001pt` syntax markers
    /// and clear task prefixes never leak as broken RTF into rich-text apps.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// Accepts only plain UTF-8 text on paste, drag-and-drop, and Services so untrusted HTML,
    /// RTF/RTFD, fonts, colors, or rulers can never enter the editor or mutate storage attributes.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// Registers only plain UTF-8 text as an accepted drag type so AppKit rejects rich/file
    /// drag flavors while keeping plain-text drops and in-editor text reordering working.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// Fails closed against direct HTML, RTF/RTFD, color, font, or file pasteboard reads.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return false }
        return super.readSelection(from: pboard, type: type)
    }

    /// Writes the selected raw Markdown directly as plain UTF-8 text because AppKit's default
    /// `NSTextView.writeSelection(to:types:)` rejects modern `.string` (`public.utf8-plain-text`)
    /// when legacy `NSStringPboardType` is excluded from `writablePasteboardTypes`.
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string), let plainText = selectedPlainText() else {
            return false
        }
        pboard.clearContents()
        return pboard.setString(plainText, forType: .string)
    }

    /// Single-type counterpart enforcing `.string`-only writes for drag/service callers.
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let plainText = selectedPlainText() else {
            return false
        }
        return pboard.setString(plainText, forType: .string)
    }

    /// Forces plain-text paste so HTML/RTF styling from external apps never corrupts Markdown.
    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    /// Blocks rich-text paste menu/service entry points from importing HTML or RTF attributes.
    override func pasteAsRichText(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    /// Registers `acceptableDragTypes` once attached to a window even when `isEditable` starts `true`.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDragTypeRegistration()
    }

    /// Extracts selected raw UTF-8 Markdown across one or more non-empty selection ranges.
    private func selectedPlainText() -> String? {
        let nsText = string as NSString
        var output = ""
        for value in selectedRanges {
            let range = value.rangeValue.clamped(toUTF16Length: nsText.length)
            guard range.length > 0 else { continue }
            if !output.isEmpty {
                output.append(MarkdownSyntax.Token.newlineString)
            }
            output.append(nsText.substring(with: range))
        }
        return output.isEmpty ? nil : output
    }
}
