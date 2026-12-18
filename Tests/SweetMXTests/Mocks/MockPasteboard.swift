// In-memory `PasteboardProtocol` double isolating clipboard tests from the system pasteboard.

import AppKit
@testable import SweetMX

/// In-memory `PasteboardProtocol` double that isolates clipboard polling and replay tests from the
/// shared macOS pasteboard while modeling the `.generatedClipboardContent` marker emitted on replay.
final class MockPasteboard: PasteboardProtocol {
    // MARK: - Configurable Properties

    private(set) var mockChangeCount: Int = 0
    private(set) var mockStringContent: String?
    private(set) var mockImageData: [NSPasteboard.PasteboardType: Data] = [:]
    /// Tracks whether the latest write came from `replayData` so `types` exposes the self-generated
    /// marker until a simulated external copy clears it.
    private var didReplay = false

    // MARK: - Invocation Tracking

    var stringForTypeCalls: [NSPasteboard.PasteboardType] = []
    var dataForTypeCalls: [NSPasteboard.PasteboardType] = []
    var clearContentsCalls: Int = 0
    /// UTF-8 string payloads written through `replayData(_:forType:source:)`.
    var setStringCalls: [(string: String, type: NSPasteboard.PasteboardType)] = []

    // MARK: - PasteboardProtocol Implementation

    let readAccess = ClipboardReadAccess.allowed

    var changeCount: Int {
        mockChangeCount
    }

    var types: [NSPasteboard.PasteboardType]? {
        Array(mockImageData.keys) + (mockStringContent == nil ? [] : [.string]) +
            (didReplay ? [.generatedClipboardContent] : [])
    }

    func string(forType dataType: NSPasteboard.PasteboardType) -> String? {
        stringForTypeCalls.append(dataType)
        return mockStringContent
    }

    func data(forType dataType: NSPasteboard.PasteboardType) -> Data? {
        dataForTypeCalls.append(dataType)
        return mockImageData[dataType]
    }

    func replayData(_ data: Data, forType dataType: NSPasteboard.PasteboardType, source _: String?) -> Int? {
        if dataType == .string {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            setStringCalls.append((string: text, type: dataType))
            simulateExternalChange(content: text)
        } else {
            simulateExternalImageChange(imageData: data, type: dataType)
        }
        clearContentsCalls += 1
        didReplay = true
        return changeCount
    }

    // MARK: - Helper Methods

    func resetInvocations() {
        stringForTypeCalls = []
        dataForTypeCalls = []
        clearContentsCalls = 0
        setStringCalls = []
    }

    /// Models another app copying text by advancing `changeCount` and clearing image and replay state.
    func simulateExternalChange(content: String?) {
        didReplay = false
        mockStringContent = content
        mockImageData = [:]
        mockChangeCount += 1
    }

    /// Models another app copying image data by advancing `changeCount` and clearing text and replay state.
    func simulateExternalImageChange(imageData: Data, type: NSPasteboard.PasteboardType = .png) {
        didReplay = false
        mockStringContent = nil
        mockImageData = [type: imageData]
        mockChangeCount += 1
    }

    /// Seeds pre-existing pasteboard contents without advancing `changeCount`, modeling state present at launch.
    func setInitialState(content: String?, changeCount: Int) {
        didReplay = false
        mockStringContent = content
        mockChangeCount = changeCount
    }
}
