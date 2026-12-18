// Immutable clipboard item values, search match records, removal commands, and retention budgeting.
//
// Separated from `ClipboardManager` and `ClipboardHistoryStore` so archiving, search indexing,
// UI models, and replay consume pure value types without coupling back to the monitor or store.

import AppKit
import ImageIO

/// Distinguishes searchable UTF-8 text clips from image clips whose bytes live in `ClipboardImageStore`
/// and must be replayed in their original encoding.
nonisolated enum ClipboardContentType: String, Codable, Sendable {
    case text
    case image
}

/// Scope of a user-confirmed clipboard history removal operation.
nonisolated enum ClipboardHistoryRemoval: Sendable {
    /// Removes a single clip by identity so concurrent copies remain untouched.
    case item(UUID)
    /// Clears all clips, authorizes replacing an unreadable archive, and sweeps orphan image files.
    case all
}

/// Pairs a matching clip with its score and character indices so UI rows highlight without re-matching.
nonisolated struct ClipboardSearchMatch: Sendable {
    let item: ClipboardItem
    let score: Int
    let matchedIndices: [Int]
}

/// One captured text or image clip with stable identity, timestamp, and optional source bundle ID.
nonisolated struct ClipboardItem: Decodable, Sendable {
    /// Distinguish repeated copies, and name the clip's image file in `ClipboardImageStore`, so it is
    /// archived and survives a restart. Archives written before it existed get a fresh id on load.
    let id: UUID
    /// UTF-8 text payload, or the `"[Image]"` placeholder for image clips so rows and search have text.
    let content: String
    /// Capture time evaluated against `ClipboardHistoryLimits.cutoff(at:)` for expiration.
    let timestamp: Date
    /// Selects text vs image storage, equality, and replay behavior.
    let contentType: ClipboardContentType
    /// The original image bytes, so replay does not change the image encoding. Held as a file reference
    /// once saved, not as bytes, because history keeps every image for the whole run.
    let image: ClipboardImagePayload?
    /// Bundle id of the app the clip came from, so the preview can say where it was copied. The writer's
    /// own `org.nspasteboard.source` declaration wins; without one it is the frontmost app when the poll
    /// noticed the change, which can be wrong if focus moved within one poll interval or a background
    /// tool wrote the clipboard. Metadata only; optional because history saved by earlier versions has none.
    let sourceBundleID: String?

    /// Keys of the record shape that `init(from:)` reads, where `imageData` holds the image as Base64.
    private enum CodingKeys: String, CodingKey {
        case content, timestamp, contentType, imageData, sourceBundleID
    }

    /// Creates a newly captured text clip with a fresh identity and current timestamp.
    init(content: String, sourceBundleID: String? = nil) {
        id = UUID()
        self.content = content
        timestamp = Date()
        contentType = .text
        image = nil
        self.sourceBundleID = sourceBundleID
    }

    /// Creates a newly captured image clip, hashing `imageData` into an in-memory payload until saved.
    init(imageData: Data, sourceBundleID: String? = nil) {
        id = UUID()
        content = "[Image]"
        timestamp = Date()
        contentType = .image
        image = ClipboardImagePayload(bytes: imageData)
        self.sourceBundleID = sourceBundleID
    }

    /// Rebuilds a clip read back from the archive, keeping its id so its image file stays attached.
    init(id: UUID, content: String, timestamp: Date, contentType: ClipboardContentType, image: ClipboardImagePayload?, sourceBundleID: String?) {
        self.id = id
        self.content = content
        self.timestamp = timestamp
        self.contentType = contentType
        self.image = image
        self.sourceBundleID = sourceBundleID
    }

    /// The same clip after a save wrote its image file, so history stops holding the bytes.
    func withStoredImage(in store: ClipboardImageStore) -> ClipboardItem {
        guard let image, image.isInMemory else { return self }
        return ClipboardItem(id: id, content: content, timestamp: timestamp, contentType: contentType, image: image.storedCopy(in: store, id: id), sourceBundleID: sourceBundleID)
    }

    /// Decoded by hand so legacy record shapes without `sourceBundleID` still load; a missing key
    /// must mean "unknown source", never a failed load that drops history. Production archive decoding
    /// uses `ClipboardHistoryArchive` (`[StoredClip]`); this path remains for legacy-format decoding.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID()
        content = try container.decode(String.self, forKey: .content)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        contentType = try container.decode(ClipboardContentType.self, forKey: .contentType)
        // Text that is not Base64 leaves the clip without an image, which retention then drops.
        image = try container.decodeIfPresent(String.self, forKey: .imageData)
            .flatMap { Data(base64Encoded: $0) }
            .map(ClipboardImagePayload.init(bytes:))
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
    }

    /// Deduplicate neighboring copies without conflating distinct history entries.
    func hasSamePayload(as other: ClipboardItem) -> Bool {
        guard contentType == other.contentType else { return false }
        guard contentType == .image else { return content == other.content }
        guard let image, let otherImage = other.image else { return false }
        return image.hasSameBytes(as: otherImage)
    }

    /// Identify the original format because older history stores only the bytes. Throws when the image
    /// file cannot be read, so replay can report it instead of pasting nothing.
    func imageRepresentation() throws -> (data: Data, type: NSPasteboard.PasteboardType)? {
        guard let data = try imageBytes(),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let identifier = CGImageSourceGetType(source) else { return nil }

        let type = NSPasteboard.PasteboardType(identifier as String)
        guard type == .png || type == .tiff else { return nil }
        return (data, type)
    }

    /// The original image bytes, read from the clip's image file when it is saved. Internal so
    /// persistence can write them and the image cache can decode them.
    func imageBytes() throws -> Data? {
        guard contentType == .image else { return nil }
        return try image?.bytes()
    }
}

nonisolated extension ClipboardHistoryLimits {
    /// Filters `history` (newest first) to unexpired clips fitting within `itemCount` and `payloadBudget`.
    static func retained(_ history: [ClipboardItem], at now: Date = Date()) -> [ClipboardItem] {
        var remaining = payloadBudget
        var retained: [ClipboardItem] = []
        let earliest = cutoff(at: now)
        for item in history where item.timestamp >= earliest {
            guard let cost = storageCost(of: item) else { continue }
            // Keep the newest supported clips together and evict the oldest when the budget fills.
            guard cost <= remaining, retained.count < itemCount else { break }
            retained.append(item)
            remaining -= cost
        }
        return retained
    }

    private static func storageCost(of item: ClipboardItem) -> Int? {
        let textSize = item.content.utf8.count
        guard textSize <= textBytes else { return nil }
        // Budget for JSON escaping without re-encoding history during capture or search.
        let textCost = textSize * maximumJSONEscapeBytes
        guard item.contentType == .image else { return textCost }
        // An image clip without bytes cannot be shown or pasted, so it is not kept.
        guard let byteCount = item.image?.byteCount, byteCount <= imageBytes else { return nil }
        // Costed at its Base64 size, as when images sat inline in the archive, so keeping bytes out of
        // memory does not change how many clips history keeps.
        return textCost + base64GroupWidth * ((byteCount + base64GroupBytes - 1) / base64GroupBytes)
    }
}
