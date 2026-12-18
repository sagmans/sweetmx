// Retina `@2x` ScreenCaptureKit window capture and rendered-pixel WCAG 2.1 contrast analysis.
//
// Captures real WindowServer-composited pixels (including macOS 26 Liquid Glass over controlled
// backdrops), verifies `@2x` Retina resolution, saves PNG evidence files into a verified `0700`
// screenshots subdirectory, and computes contrast ratios directly from rendered sRGB pixels.

#if DEBUG
    import AppKit
    import CoreGraphics
    import Foundation
    import ImageIO
    import OSLog
    import ScreenCaptureKit
    import UniformTypeIdentifiers
    import WMPlatform

    /// Region inside panel top-left coordinates sampled for rendered-pixel WCAG 2.1 contrast.
    struct DogfoodContrastZone {
        let name: String
        let textRect: CGRect
        let backgroundRect: CGRect
        let isDarkAppearance: Bool
        let minRatio: Double
    }

    /// Result of capturing a `@2x` Retina screenshot and measuring contrast zones from its pixels.
    struct DogfoodCaptureResult {
        let relativePath: String
        let pixelWidth: Int
        let pixelHeight: Int
        let expectedPixelWidth: Int
        let expectedPixelHeight: Int
        let contrastMetrics: [DogfoodMetricJSON]
    }

    /// Captures Retina WindowServer frames of `ScratchpadPanel` and analyzes pixel luminance contrast.
    final class ScratchpadDogfoodCapture {
        private enum PixelConst {
            static let bytesPerPixel = 4
            static let bitsPerComponent = 8
            static let maxChannel: Double = 255.0
            /// Samples the extreme 2% foreground luminance tail so anti-aliased edges never skew contrast.
            static let foregroundPercentile: Double = 0.02
            /// WCAG 2.0 sRGB linearization threshold (IEC 61966-2-1 uses `0.04045`).
            static let srgbThreshold: Double = 0.03928
            static let srgbLowDivisor: Double = 12.92
            static let srgbOffset: Double = 0.055
            static let srgbHighDivisor: Double = 1.055
            static let srgbGamma: Double = 2.4
            static let lumR: Double = 0.2126
            static let lumG: Double = 0.7152
            static let lumB: Double = 0.0722
            static let contrastOffset: Double = 0.05
        }

        private let logger = Logger(subsystem: LogSubsystem.name, category: "scratchpad-dogfood-capture")
        private let screenshotsDir: URL
        private let screenshotsDirValid: Bool
        private var cachedShareableDisplays: [SCDisplay] = []
        private var cachedTargetWindows: [CGWindowID: SCWindow] = [:]

        init(outputDir: URL) {
            screenshotsDir = outputDir.appendingPathComponent("screenshots", isDirectory: true)
            if !FileManager.default.fileExists(atPath: screenshotsDir.path) {
                do {
                    try FileManager.default.createDirectory(
                        at: screenshotsDir,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: PrivateFileStore.Limit.directoryMode]
                    )
                } catch {
                    logger.error("Failed to create screenshots directory: \(error.localizedDescription, privacy: .public)")
                }
            }
            screenshotsDirValid = ScratchpadDogfoodConfiguration.isVerifiedPrivateDirectory(screenshotsDir.path)
            if !screenshotsDirValid {
                logger.error("Screenshots directory failed non-symlink owner-0700 check")
            }
        }

        /// Captures only our isolated backdrop window and `ScratchpadPanel` composited at `@2x` Retina
        /// so unrelated desktop windows, notifications, or lock overlays never intrude into evidence.
        func capture(
            name: String,
            panel: NSWindow,
            backdropWindow: NSWindow,
            screen: NSScreen,
            contrastZones: [DogfoodContrastZone] = []
        ) async -> DogfoodCaptureResult? {
            guard screenshotsDirValid else {
                logger.error("Skipping capture \(name, privacy: .public): screenshots directory failed security check")
                return nil
            }
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let backdropID = CGWindowID(exactly: backdropWindow.windowNumber),
                  let panelID = CGWindowID(exactly: panel.windowNumber)
            else {
                logger.error("Unable to resolve display or window IDs for \(name, privacy: .public)")
                return nil
            }
            guard let (scDisplay, includedWindows) = await resolveDisplayAndWindows(displayID: displayID, windowIDs: [backdropID, panelID]) else {
                logger.error("ScreenCaptureKit did not return display or target windows for \(name, privacy: .public)")
                return nil
            }

            let margin = ScratchpadDogfoodThreshold.captureMarginPoints
            let captureBounds = resolveSourceRect(for: panel, margin: margin, on: screen, display: scDisplay)
            let sourceRect = captureBounds.sourceRect
            let scale = max(ScratchpadDogfoodThreshold.backingScaleMinimum, screen.backingScaleFactor)
            let expectedW = Int((sourceRect.width * scale).rounded())
            let expectedH = Int((sourceRect.height * scale).rounded())
            guard expectedW > 0, expectedH > 0 else { return nil }

            let filter = SCContentFilter(display: scDisplay, including: includedWindows)
            let config = SCStreamConfiguration()
            config.sourceRect = sourceRect
            config.width = expectedW
            config.height = expectedH
            config.scalesToFit = false
            config.showsCursor = false

            guard let cgImage = try? await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            ) else {
                logger.error("SCScreenshotManager.captureImage failed for \(name, privacy: .public)")
                return nil
            }

            let fileName = "\(name).png"
            let fileURL = screenshotsDir.appendingPathComponent(fileName)
            guard writePNG(cgImage, to: fileURL) else {
                logger.error("Failed to write PNG for \(name, privacy: .public)")
                return nil
            }

            let contrastMetrics = evaluateContrastZones(
                contrastZones,
                in: cgImage,
                panelOriginOffset: captureBounds.panelOriginOffset,
                scale: scale
            )
            return DogfoodCaptureResult(
                relativePath: "screenshots/\(fileName)",
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height,
                expectedPixelWidth: expectedW,
                expectedPixelHeight: expectedH,
                contrastMetrics: contrastMetrics
            )
        }

        /// Converts Cocoa bottom-left panel bounds into top-left display-relative CoreGraphics coordinates.
        private func resolveSourceRect(
            for panel: NSWindow,
            margin: CGFloat,
            on screen: NSScreen,
            display: SCDisplay
        ) -> (sourceRect: CGRect, panelOriginOffset: CGPoint) {
            let captureCocoa = panel.frame.insetBy(dx: -margin, dy: -margin)
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
            let captureCG = CGRect(
                x: captureCocoa.minX,
                y: primaryHeight - captureCocoa.maxY,
                width: captureCocoa.width,
                height: captureCocoa.height
            )
            let originX = max(0, captureCG.minX - display.frame.minX)
            let originY = max(0, captureCG.minY - display.frame.minY)
            let remainingW = max(0, display.frame.width - originX)
            let remainingH = max(0, display.frame.height - originY)
            let sourceRect = CGRect(
                x: originX,
                y: originY,
                width: min(captureCG.width, remainingW),
                height: min(captureCG.height, remainingH)
            )
            let panelOriginOffset = CGPoint(
                x: (captureCG.minX + margin) - (display.frame.minX + originX),
                y: (captureCG.minY + margin) - (display.frame.minY + originY)
            )
            return (sourceRect, panelOriginOffset)
        }

        /// Caches `SCDisplay` and target `SCWindow` lookups to avoid repeated ScreenCaptureKit enumerations.
        private func resolveDisplayAndWindows(
            displayID: CGDirectDisplayID,
            windowIDs: [CGWindowID]
        ) async -> (SCDisplay, [SCWindow])? {
            if let display = cachedShareableDisplays.first(where: { $0.displayID == displayID }) {
                let cached = windowIDs.compactMap { cachedTargetWindows[$0] }
                if cached.count == windowIDs.count {
                    return (display, cached)
                }
            }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else {
                return nil
            }
            cachedShareableDisplays = content.displays
            for window in content.windows where windowIDs.contains(window.windowID) {
                cachedTargetWindows[window.windowID] = window
            }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }
            let matched = windowIDs.compactMap { cachedTargetWindows[$0] }
            guard matched.count == windowIDs.count else { return nil }
            return (display, matched)
        }

        /// Encodes a PNG in memory and writes it atomically with `0600` permissions via `PrivateFileStore`.
        private func writePNG(_ image: CGImage, to url: URL) -> Bool {
            let encoded = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                encoded as CFMutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else { return false }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return false }
            return PrivateFileStore.write(
                encoded as Data,
                to: url,
                tempPrefix: ".screenshot-",
                maxBytes: ScratchpadDogfoodThreshold.maxScreenshotBytes
            ) == .written
        }

        /// Computes WCAG 2.1 ratios using median background luminance and extreme foreground percentiles.
        private func evaluateContrastZones(
            _ zones: [DogfoodContrastZone],
            in image: CGImage,
            panelOriginOffset: CGPoint,
            scale: CGFloat
        ) -> [DogfoodMetricJSON] {
            guard !zones.isEmpty else { return [] }
            guard let rgba = extractSRGBPixels(from: image) else {
                return zones.map { zone in
                    DogfoodMetricJSON(
                        name: "contrast.\(zone.name)",
                        passed: false,
                        value: 0,
                        threshold: ">= \(zone.minRatio):1",
                        unit: "ratio",
                        detail: "Failed to extract sRGB pixels from captured image"
                    )
                }
            }
            return zones.map { zone in
                let textLums = sampleLuminances(in: zone.textRect, buffer: rgba, offset: panelOriginOffset, scale: scale)
                let bgLums = sampleLuminances(in: zone.backgroundRect, buffer: rgba, offset: panelOriginOffset, scale: scale)
                guard !textLums.isEmpty, !bgLums.isEmpty else {
                    return DogfoodMetricJSON(
                        name: "contrast.\(zone.name)",
                        passed: false,
                        value: 0,
                        threshold: ">= \(zone.minRatio):1",
                        unit: "ratio",
                        detail: "Empty sample region (text=\(textLums.count) bg=\(bgLums.count))"
                    )
                }
                let sortedText = textLums.sorted()
                let sortedBG = bgLums.sorted()
                let bgMedian = sortedBG[sortedBG.count / 2]
                let fgIndex = zone.isDarkAppearance
                    ? max(0, Int(Double(sortedText.count - 1) * (1.0 - PixelConst.foregroundPercentile)))
                    : min(sortedText.count - 1, Int(Double(sortedText.count - 1) * PixelConst.foregroundPercentile))
                let fgLum = sortedText[fgIndex]
                let lighter = max(fgLum, bgMedian)
                let darker = min(fgLum, bgMedian)
                let ratio = (lighter + PixelConst.contrastOffset) / (darker + PixelConst.contrastOffset)
                return DogfoodMetricJSON(
                    name: "contrast.\(zone.name)",
                    passed: ratio >= zone.minRatio,
                    value: ratio,
                    threshold: ">= \(zone.minRatio):1",
                    unit: "ratio",
                    detail: String(format: "fgLum=%.3f bgLum=%.3f", fgLum, bgMedian)
                )
            }
        }

        private struct RGBABuffer {
            let width: Int
            let height: Int
            let bytes: [UInt8]
        }

        /// Converts the capture into 8-bit sRGB RGBA so Display P3 frames match sRGB luminance formulas.
        private func extractSRGBPixels(from image: CGImage) -> RGBABuffer? {
            let width = image.width
            let height = image.height
            guard width > 0, height > 0, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
                return nil
            }
            var bytes = [UInt8](repeating: 0, count: width * height * PixelConst.bytesPerPixel)
            let bytesPerRow = width * PixelConst.bytesPerPixel
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let context = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: PixelConst.bitsPerComponent,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return RGBABuffer(width: width, height: height, bytes: bytes)
        }

        private func sampleLuminances(
            in panelRect: CGRect,
            buffer: RGBABuffer,
            offset: CGPoint,
            scale: CGFloat
        ) -> [Double] {
            let minX = max(0, Int(((panelRect.minX + offset.x) * scale).rounded(.down)))
            let maxX = min(buffer.width, Int(((panelRect.maxX + offset.x) * scale).rounded(.up)))
            let minY = max(0, Int(((panelRect.minY + offset.y) * scale).rounded(.down)))
            let maxY = min(buffer.height, Int(((panelRect.maxY + offset.y) * scale).rounded(.up)))
            guard maxX > minX, maxY > minY else { return [] }

            var values: [Double] = []
            values.reserveCapacity((maxX - minX) * (maxY - minY))
            for py in minY ..< maxY {
                let rowStart = py * buffer.width * PixelConst.bytesPerPixel
                for px in minX ..< maxX {
                    let idx = rowStart + px * PixelConst.bytesPerPixel
                    let r = linearize(Double(buffer.bytes[idx]) / PixelConst.maxChannel)
                    let g = linearize(Double(buffer.bytes[idx + 1]) / PixelConst.maxChannel)
                    let b = linearize(Double(buffer.bytes[idx + 2]) / PixelConst.maxChannel)
                    values.append(PixelConst.lumR * r + PixelConst.lumG * g + PixelConst.lumB * b)
                }
            }
            return values
        }

        private func linearize(_ channel: Double) -> Double {
            if channel <= PixelConst.srgbThreshold {
                return channel / PixelConst.srgbLowDivisor
            }
            return pow((channel + PixelConst.srgbOffset) / PixelConst.srgbHighDivisor, PixelConst.srgbGamma)
        }
    }
#endif
