// Top-level orchestrator for isolated Quick Scratchpad real-app dogfood runs.
//
// Executes all matching scenarios from Groups A–F, writes `report.json` and `summary.txt` into the
// verified `0700` output directory with explicit failure propagation, and returns pass/fail status.

#if DEBUG
    import Foundation
    import OSLog
    import WMPlatform

    /// Runs the isolated Quick Scratchpad dogfood suite and persists structured JSON/text reports.
    enum ScratchpadDogfoodRunner {
        typealias Configuration = ScratchpadDogfoodConfiguration

        private static let logger = Logger(subsystem: LogSubsystem.name, category: "scratchpad-dogfood-runner")

        /// Logs why dogfood startup failed closed before `main.swift` exits non-zero.
        static func logConfigurationError(_ reason: String) {
            logger.error("Quick Scratchpad dogfood configuration rejected: \(reason, privacy: .public)")
        }

        /// Runs matching Groups A–F, persists reports, and returns `false` if zero scenarios matched
        /// or report writing failed so empty filters can never pass silently.
        static func run(harness: ScratchpadDogfoodHarness) async -> Bool {
            await ScratchpadDogfoodScenariosAB.runAll(on: harness)
            await ScratchpadDogfoodScenariosCD.runAll(on: harness)
            await ScratchpadDogfoodScenariosEF.runAll(on: harness)

            let scenarios = harness.scenarioReports
            let passedScenarios = scenarios.filter(\.passed).count
            let allMetrics = scenarios.flatMap(\.metrics)
            let passedMetrics = allMetrics.filter(\.passed).count

            let report = DogfoodReportJSON(
                timestamp: ISO8601DateFormatter().string(from: Date()),
                backingScaleFactor: Double(harness.screen.backingScaleFactor),
                summary: DogfoodSummaryJSON(
                    totalScenarios: scenarios.count,
                    passedScenarios: passedScenarios,
                    failedScenarios: scenarios.count - passedScenarios,
                    totalMetrics: allMetrics.count,
                    passedMetrics: passedMetrics,
                    failedMetrics: allMetrics.count - passedMetrics
                ),
                scenarios: scenarios
            )

            let wroteReport = writeReport(report, to: harness.configuration.outputDir)
            return wroteReport && !scenarios.isEmpty && passedScenarios == scenarios.count
        }

        /// Atomically writes `report.json` and `summary.txt` with `0600` permissions via `PrivateFileStore`.
        private static func writeReport(_ report: DogfoodReportJSON, to outputDir: URL) -> Bool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let reportURL = outputDir.appendingPathComponent("report.json")
            let summaryURL = outputDir.appendingPathComponent("summary.txt")

            do {
                let data = try encoder.encode(report)
                guard PrivateFileStore.write(
                    data,
                    to: reportURL,
                    tempPrefix: ".report-",
                    maxBytes: ScratchpadDogfoodThreshold.maxReportBytes
                ) == .written else {
                    logger.error("Failed to atomically persist report.json with 0600 permissions")
                    return false
                }
                let text = renderSummary(report)
                guard PrivateFileStore.write(
                    Data(text.utf8),
                    to: summaryURL,
                    tempPrefix: ".summary-",
                    maxBytes: ScratchpadDogfoodThreshold.maxReportBytes
                ) == .written else {
                    logger.error("Failed to atomically persist summary.txt with 0600 permissions")
                    return false
                }
                return true
            } catch {
                logger.error("Failed to write Quick Scratchpad dogfood report: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        /// Formats a scannable PASS/FAIL digest listing only failed metric lines under each scenario.
        private static func renderSummary(_ report: DogfoodReportJSON) -> String {
            var lines: [String] = [
                "Quick Scratchpad Dogfood Report (\(report.timestamp))",
                "Scale: @\(Int(report.backingScaleFactor))x  Scenarios: \(report.summary.passedScenarios)/\(report.summary.totalScenarios) passed  Metrics: \(report.summary.passedMetrics)/\(report.summary.totalMetrics) passed",
                "",
            ]
            for scenario in report.scenarios {
                let status = scenario.passed ? "PASS" : "FAIL"
                lines.append("[\(status)] \(scenario.id) (\(scenario.panelSize) \(scenario.appearance) \(scenario.backdrop)) — \(scenario.title)")
                for metric in scenario.metrics where !metric.passed {
                    lines.append("  FAIL \(metric.name): value=\(metric.value) \(metric.unit) expected \(metric.threshold) \(metric.detail)")
                }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }
#endif
