// Isolated debug-only configuration, thresholds, frame registry, and report schema for Quick Scratchpad dogfooding.
//
// Compiled exclusively in DEBUG builds so `make release-check` proves zero dogfood code ships in Release.
// Enforces fail-closed `0700` owner-only directory verification before any isolated run reads or writes disk.

#if DEBUG
    import AppKit
    import Darwin
    import Foundation
    import SwiftUI

    /// Thresholds governing quantitative pass/fail gates across all Quick Scratchpad dogfood scenarios.
    enum ScratchpadDogfoodThreshold {
        static let directoryMode: mode_t = 0o700
        static let fileMode: mode_t = 0o600
        static let othersMask: mode_t = 0o077
        static let permissionMask: mode_t = 0o7777
        static let backingScaleMinimum: CGFloat = 2.0
        static let captureMarginPoints: CGFloat = 16
        static let placeholderMaxDX: CGFloat = 0.5
        static let placeholderMaxDY: CGFloat = 1.0
        static let checkboxMaxVerticalOffset: CGFloat = 0.5
        static let checkboxMaxVerticalSpread: CGFloat = 0.5
        static let checkboxToggleMaxJitterX: CGFloat = 0.25
        static let checkboxGapMin: CGFloat = 4.0
        static let checkboxGapMax: CGFloat = 9.0
        static let hangingIndentMaxDrift: CGFloat = 0.5
        static let codeCardMinOuterGap: CGFloat = 4.0
        static let codeCardMinInnerPadX: CGFloat = 6.0
        static let codeCardMinInnerPadY: CGFloat = 4.0
        static let codeCardMaxPadYAsymmetry: CGFloat = 4.0
        static let inactiveFenceMaxHeight: CGFloat = 2.0
        static let inactiveFenceMaxFontSize: CGFloat = 0.5
        static let blockquoteGapMin: CGFloat = 6.0
        static let blockquoteGapMax: CGFloat = 11.0
        static let blockquoteLineHeightMaxDiff: CGFloat = 0.5
        static let linkPhantomMaxExtraWidth: CGFloat = 0.5
        static let headingLine0MaxTopDelta: CGFloat = 2.0
        static let minCaretHeight: CGFloat = 14.0
        static let minScrollBottomPadding: CGFloat = 8.0
        static let minChromeMinWidth: CGFloat = 12.0
        static let maxFooterItemHeight: CGFloat = 22.0
        static let chromeOverlapTolerance: CGFloat = 0.5
        static let minTextContrastRatio: Double = 4.5
        static let minPlaceholderContrastRatio: Double = 3.0
        static let settleIterations = 4
        static let settleDelayNanoseconds: UInt64 = 45_000_000
    }

    /// Environment variable keys activating isolated Quick Scratchpad dogfood mode in DEBUG builds.
    enum ScratchpadDogfoodEnv {
        static let workDir = "SWEETMX_SCRATCHPAD_DOGFOOD_DIR"
        static let outputDir = "SWEETMX_SCRATCHPAD_DOGFOOD_OUT"
        static let filter = "SWEETMX_SCRATCHPAD_DOGFOOD_FILTER"
    }

    /// Validated directory configuration parsed from environment variables for an isolated dogfood run.
    struct ScratchpadDogfoodConfiguration: Sendable {
        let workDir: URL
        let outputDir: URL
        let filterPrefixes: [String]

        /// Parses dogfood environment variables and fails closed unless both directories are owned `0700` folders.
        static func fromEnvironment() -> ScratchpadDogfoodConfiguration? {
            let env = ProcessInfo.processInfo.environment
            guard let rawWork = env[ScratchpadDogfoodEnv.workDir], !rawWork.isEmpty else {
                return nil
            }
            let rawOut = env[ScratchpadDogfoodEnv.outputDir] ?? rawWork
            guard isVerifiedPrivateDirectory(rawWork), isVerifiedPrivateDirectory(rawOut) else {
                Darwin.exit(EXIT_FAILURE)
            }
            let rawFilter = env[ScratchpadDogfoodEnv.filter] ?? ""
            let prefixes = rawFilter
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return ScratchpadDogfoodConfiguration(
                workDir: URL(fileURLWithPath: rawWork, isDirectory: true),
                outputDir: URL(fileURLWithPath: rawOut, isDirectory: true),
                filterPrefixes: prefixes
            )
        }

        /// Verifies via `lstat` that `path` is an existing non-symlink directory owned by this user with `0700` mode.
        static func isVerifiedPrivateDirectory(_ path: String) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
                && info.st_uid == geteuid()
                && (info.st_mode & ScratchpadDogfoodThreshold.othersMask) == 0
        }

        func matches(scenarioID: String) -> Bool {
            guard !filterPrefixes.isEmpty else { return true }
            return filterPrefixes.contains { prefix in
                scenarioID.localizedCaseInsensitiveContains(prefix) || scenarioID.hasPrefix(prefix)
            }
        }
    }

    /// Live registry capturing SwiftUI chrome frames in the root panel coordinate space during dogfood runs.
    final class ScratchpadDogfoodFrameRegistry {
        static let shared = ScratchpadDogfoodFrameRegistry()
        static let coordinateSpaceName = "ScratchpadDogfoodRootSpace"

        private var frames: [ScratchpadDogfoodFrameKey: CGRect] = [:]

        func record(_ key: ScratchpadDogfoodFrameKey, frame: CGRect) {
            frames[key] = frame
        }

        func remove(_ key: ScratchpadDogfoodFrameKey) {
            frames.removeValue(forKey: key)
        }

        func frame(for key: ScratchpadDogfoodFrameKey) -> CGRect? {
            frames[key]
        }

        func reset() {
            frames.removeAll()
        }
    }

    /// Zero-layout-impact SwiftUI modifier reporting a chrome subview's frame into `ScratchpadDogfoodFrameRegistry`.
    struct ScratchpadDogfoodFrameProbe: ViewModifier {
        let key: ScratchpadDogfoodFrameKey

        func body(content: Content) -> some View {
            content.background(
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named(ScratchpadDogfoodFrameRegistry.coordinateSpaceName))
                    Color.clear
                        .onAppear {
                            ScratchpadDogfoodFrameRegistry.shared.record(key, frame: frame)
                        }
                        .onChange(of: frame) { _, updated in
                            ScratchpadDogfoodFrameRegistry.shared.record(key, frame: updated)
                        }
                        .onDisappear {
                            ScratchpadDogfoodFrameRegistry.shared.remove(key)
                        }
                }
            )
        }
    }

    // MARK: - Structured JSON Report Schema

    struct DogfoodRectJSON: Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        init(_ rect: CGRect) {
            x = Self.round2(rect.origin.x)
            y = Self.round2(rect.origin.y)
            width = Self.round2(rect.size.width)
            height = Self.round2(rect.size.height)
        }

        private static func round2(_ value: CGFloat) -> Double {
            (Double(value) * 100).rounded() / 100
        }
    }

    struct DogfoodMetricJSON: Codable, Sendable {
        let name: String
        let passed: Bool
        let value: Double
        let threshold: String
        let unit: String
        let detail: String

        init(name: String, passed: Bool, value: Double, threshold: String, unit: String, detail: String = "") {
            self.name = name
            self.passed = passed
            self.value = (value * 1000).rounded() / 1000
            self.threshold = threshold
            self.unit = unit
            self.detail = detail
        }
    }

    struct DogfoodScenarioJSON: Codable, Sendable {
        let id: String
        let group: String
        let title: String
        let appearance: String
        let backdrop: String
        let panelSize: String
        let passed: Bool
        let screenshots: [String]
        let metrics: [DogfoodMetricJSON]
    }

    struct DogfoodSummaryJSON: Codable, Sendable {
        let totalScenarios: Int
        let passedScenarios: Int
        let failedScenarios: Int
        let totalMetrics: Int
        let passedMetrics: Int
        let failedMetrics: Int
    }

    struct DogfoodReportJSON: Codable, Sendable {
        let timestamp: String
        let backingScaleFactor: Double
        let summary: DogfoodSummaryJSON
        let scenarios: [DogfoodScenarioJSON]
    }
#endif
