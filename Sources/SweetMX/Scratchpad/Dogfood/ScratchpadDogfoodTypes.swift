// Isolated debug-only configuration, thresholds, frame registry, and report schema for Quick Scratchpad dogfooding.
//
// Compiled exclusively in DEBUG builds so `make release-check` proves zero dogfood code ships in Release.
// Enforces fail-closed `0700` owner-only directory verification and rejects live Application Support paths.

#if DEBUG
    import AppKit
    import Darwin
    import Foundation
    import SwiftUI
    import WMPlatform

    /// Thresholds, panel sizes, and sampling constants governing Quick Scratchpad dogfood scenarios.
    enum ScratchpadDogfoodThreshold {
        /// Group/world-readable mode injected by F05 to prove `.refusedUnsafe` locks out loose permissions.
        static let unsafeFileMode: mode_t = 0o644
        static let maxReportBytes = 16 * 1024 * 1024
        static let maxScreenshotBytes = 32 * 1024 * 1024

        static let minPanelSize = CGSize(width: 320, height: 420)
        static let defaultPanelSize = ScratchpadTokens.Layout.defaultSize
        static let widePanelSize = CGSize(width: 680, height: 640)
        static let backdropInitialSide: CGFloat = 760
        static let backdropInsetMargin: CGFloat = 48

        static let backingScaleMinimum: CGFloat = 2.0
        static let captureMarginPoints: CGFloat = 16
        static let retinaPixelTolerance = 2
        static let clickReleaseDelaySeconds: TimeInterval = 0.005
        static let metricRoundingScale: Double = 1000
        /// Fallback value guaranteeing `atMost` checks fail loudly when a geometry probe returns no rect.
        static let sentinelFailureValue: CGFloat = 99
        static let visibleAlphaFloor: CGFloat = 0.05
        static let activeFenceMinFontSize: CGFloat = 10.0
        static let caretWidth: CGFloat = 2.0
        static let overLimitExtraBytes = 64
        static let bodyClickOffsetX: CGFloat = 60

        static let contrastSampleMaxWidth: CGFloat = 180
        static let contrastBackgroundGapX: CGFloat = 8
        static let contrastBackgroundRightMargin: CGFloat = 56
        static let contrastBackgroundWidth: CGFloat = 32
        static let contrastBackgroundInsetY: CGFloat = 2
        static let contrastBackgroundMinHeight: CGFloat = 6
        static let placeholderContrastGapY: CGFloat = 18
        static let placeholderContrastBGWidth: CGFloat = 140
        static let placeholderContrastBGHeight: CGFloat = 18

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

    /// Launch decision returned by `ScratchpadDogfoodConfiguration.fromEnvironment()` so `main.swift` owns process exit.
    enum ScratchpadDogfoodLaunch: Sendable {
        /// Environment variable is unset; proceed with normal SweetMX launch.
        case inactive
        /// Directories passed owner-only `0700` and live-data exclusion checks.
        case run(ScratchpadDogfoodConfiguration)
        /// Environment variable was set but failed validation; fail closed and exit non-zero.
        case invalid(String)
    }

    /// Validated directory configuration parsed from environment variables for an isolated dogfood run.
    struct ScratchpadDogfoodConfiguration: Sendable {
        /// Isolated `0700` directory holding the ephemeral `scratchpad.md`.
        let workDir: URL
        /// Verified `0700` destination receiving `report.json`, `summary.txt`, and `screenshots/`.
        let outputDir: URL
        /// Case-insensitive scenario ID prefixes from `SWEETMX_SCRATCHPAD_DOGFOOD_FILTER` (empty runs all).
        let filterPrefixes: [String]

        /// Parses dogfood environment variables and fails closed unless both directories are owned `0700`
        /// non-symlink folders strictly outside SweetMX's live `Application Support` directory.
        static func fromEnvironment() -> ScratchpadDogfoodLaunch {
            let env = ProcessInfo.processInfo.environment
            guard let rawWork = env[ScratchpadDogfoodEnv.workDir], !rawWork.isEmpty else {
                return .inactive
            }
            let rawOut = env[ScratchpadDogfoodEnv.outputDir] ?? rawWork
            guard isVerifiedPrivateDirectory(rawWork) else {
                return .invalid("Work directory failed non-symlink owner-0700 verification: \(rawWork)")
            }
            guard isVerifiedPrivateDirectory(rawOut) else {
                return .invalid("Output directory failed non-symlink owner-0700 verification: \(rawOut)")
            }
            let liveDataRoot = AppDataLocation.directoryURL().path
            if isInsideOrEqual(path: rawWork, root: liveDataRoot) || isInsideOrEqual(path: rawOut, root: liveDataRoot) {
                return .invalid("Refusing to run dogfood inside live SweetMX Application Support directory")
            }
            let rawFilter = env[ScratchpadDogfoodEnv.filter] ?? ""
            let prefixes = rawFilter
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return .run(ScratchpadDogfoodConfiguration(
                workDir: URL(fileURLWithPath: stripTrailingSlashes(rawWork), isDirectory: true),
                outputDir: URL(fileURLWithPath: stripTrailingSlashes(rawOut), isDirectory: true),
                filterPrefixes: prefixes
            ))
        }

        /// Strips trailing slashes (preserving `"/"`) so `lstat` never silently follows a symlinked directory path.
        static func stripTrailingSlashes(_ path: String) -> String {
            var trimmed = path
            while trimmed.count > 1, trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            return trimmed
        }

        /// Verifies via `lstat` that `path` is an existing non-symlink directory owned by this user with exact `0700` mode.
        static func isVerifiedPrivateDirectory(_ path: String) -> Bool {
            let clean = stripTrailingSlashes(path)
            var info = stat()
            guard lstat(clean, &info) == 0 else { return false }
            return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
                && info.st_uid == geteuid()
                && (info.st_mode & PrivateFileStore.Limit.permissionMask) == PrivateFileStore.Limit.directoryMode
        }

        /// Canonicalizes and case-folds both paths so case-insensitive APFS volumes fail closed
        /// regardless of whether the target directory already exists on disk.
        private static func isInsideOrEqual(path: String, root: String) -> Bool {
            let resolvedPath = URL(fileURLWithPath: stripTrailingSlashes(path)).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
            let resolvedRoot = URL(fileURLWithPath: stripTrailingSlashes(root)).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
            return resolvedPath == resolvedRoot || resolvedPath.hasPrefix(resolvedRoot + "/")
        }

        /// Matches scenarios by case-insensitive prefix so group filters (e.g. `"D"`) match only Group D.
        func matches(scenarioID: String) -> Bool {
            guard !filterPrefixes.isEmpty else { return true }
            let loweredID = scenarioID.lowercased()
            return filterPrefixes.contains { loweredID.hasPrefix($0.lowercased()) }
        }
    }

    /// Live registry capturing SwiftUI chrome frames in the root panel coordinate space when dogfood mode is active.
    final class ScratchpadDogfoodFrameRegistry {
        static let shared = ScratchpadDogfoodFrameRegistry()
        /// Shared coordinate space anchored on `ScratchpadView` so all chrome probes share one origin.
        nonisolated static let coordinateSpaceName = "ScratchpadDogfoodRootSpace"

        /// Stays `false` during normal DEBUG launches so frame probes become pass-throughs.
        var isEnabled = false
        private var frames: [String: CGRect] = [:]

        func record(_ identifier: String, frame: CGRect) {
            frames[identifier] = frame
        }

        func remove(_ identifier: String) {
            frames.removeValue(forKey: identifier)
        }

        func frame(for identifier: String) -> CGRect? {
            frames[identifier]
        }
    }

    /// Zero-overhead SwiftUI modifier reporting chrome frames via `.onGeometryChange` strictly during dogfood runs.
    struct ScratchpadDogfoodFrameProbe: ViewModifier {
        let identifier: String

        func body(content: Content) -> some View {
            if ScratchpadDogfoodFrameRegistry.shared.isEnabled {
                content
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(ScratchpadDogfoodFrameRegistry.coordinateSpaceName))
                    } action: { updated in
                        ScratchpadDogfoodFrameRegistry.shared.record(identifier, frame: updated)
                    }
                    .onDisappear {
                        ScratchpadDogfoodFrameRegistry.shared.remove(identifier)
                    }
            } else {
                content
            }
        }
    }

    // MARK: - Structured JSON Report Schema

    /// Single pass/fail quantitative measurement serialized into `report.json`.
    struct DogfoodMetricJSON: Codable, Sendable {
        let name: String
        let passed: Bool
        let value: Double
        let threshold: String
        let unit: String
        let detail: String

        /// Stores `value` rounded to 3 decimal places for readable reports; callers evaluate `passed` first.
        init(name: String, passed: Bool, value: Double, threshold: String, unit: String, detail: String = "") {
            let scale = ScratchpadDogfoodThreshold.metricRoundingScale
            self.name = name
            self.passed = passed
            self.value = (value * scale).rounded() / scale
            self.threshold = threshold
            self.unit = unit
            self.detail = detail
        }

        /// Returns a copy whose name is prefixed with `"\(tag)."` unless already variant-scoped.
        func prefixed(with tag: String) -> DogfoodMetricJSON {
            if name.hasPrefix("screenshot.") || name.hasPrefix("\(tag).") {
                return self
            }
            return DogfoodMetricJSON(
                name: "\(tag).\(name)",
                passed: passed,
                value: value,
                threshold: threshold,
                unit: unit,
                detail: detail
            )
        }

        /// Records a boolean assertion as `1`/`0` so all report entries share one numeric schema.
        static func flag(_ name: String, passed: Bool, detail: String = "") -> DogfoodMetricJSON {
            DogfoodMetricJSON(name: name, passed: passed, value: passed ? 1 : 0, threshold: "== 1", unit: "bool", detail: detail)
        }

        /// Records an exact integer expectation unless `passed` supplies a stricter combined predicate.
        static func equal(
            _ name: String,
            value: Int,
            expected: Int,
            unit: String = "count",
            passed: Bool? = nil,
            detail: String = ""
        ) -> DogfoodMetricJSON {
            DogfoodMetricJSON(
                name: name,
                passed: passed ?? (value == expected),
                value: Double(value),
                threshold: "== \(expected)",
                unit: unit,
                detail: detail
            )
        }

        /// Records an upper-bound threshold check (defaults to `value <= limit`).
        static func atMost(
            _ name: String,
            value: CGFloat,
            limit: CGFloat,
            unit: String = "pt",
            passed: Bool? = nil,
            detail: String = ""
        ) -> DogfoodMetricJSON {
            DogfoodMetricJSON(
                name: name,
                passed: passed ?? (value <= limit),
                value: Double(value),
                threshold: "<= \(limit)",
                unit: unit,
                detail: detail
            )
        }

        /// Records a lower-bound threshold check (defaults to `value >= minimum`).
        static func atLeast(
            _ name: String,
            value: CGFloat,
            minimum: CGFloat,
            unit: String = "pt",
            passed: Bool? = nil,
            detail: String = ""
        ) -> DogfoodMetricJSON {
            DogfoodMetricJSON(
                name: name,
                passed: passed ?? (value >= minimum),
                value: Double(value),
                threshold: ">= \(minimum)",
                unit: unit,
                detail: detail
            )
        }

        /// Records a bounded interval metric where the caller evaluates the full min/max condition.
        static func inRange(
            _ name: String,
            value: CGFloat,
            min: CGFloat,
            max: CGFloat,
            passed: Bool,
            unit: String = "pt",
            detail: String = ""
        ) -> DogfoodMetricJSON {
            DogfoodMetricJSON(
                name: name,
                passed: passed,
                value: Double(value),
                threshold: "[\(min), \(max)]",
                unit: unit,
                detail: detail
            )
        }
    }

    /// Per-scenario record bundling metadata, relative screenshot paths, and metric results.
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

    /// Roll-up scenario and metric pass/fail totals printed at the top of `summary.txt`.
    struct DogfoodSummaryJSON: Codable, Sendable {
        let totalScenarios: Int
        let passedScenarios: Int
        let failedScenarios: Int
        let totalMetrics: Int
        let passedMetrics: Int
        let failedMetrics: Int
    }

    /// Root document written atomically as `report.json` in the verified `0700` output directory.
    struct DogfoodReportJSON: Codable, Sendable {
        let timestamp: String
        let backingScaleFactor: Double
        let summary: DogfoodSummaryJSON
        let scenarios: [DogfoodScenarioJSON]
    }
#endif
