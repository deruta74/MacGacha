// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Launch

@MainActor extension AppModel {
    func performanceSummary(for id: String) -> PerformanceSummary? { performanceSummaries[id] }

    func offersPerformanceMeasurement(for id: String) -> Bool {
        guard let record = gameRecords[id], record.installed != nil, !record.uninstalling else { return false }
        return launchSettings(for: id).supportsPerformanceMeasurement
    }

    func measurePerformance(for id: String) -> Bool { launchSettings(for: id).measurePerformance }

    func setMeasurePerformance(_ enabled: Bool, for id: String) throws {
        var settings = launchSettings(for: id)
        settings.measurePerformance = enabled
        try saveLaunchSettings(settings, for: id)
    }

    func refreshPerformanceHistory() async {
        let revision = UUID()
        performanceRefreshRevision = revision
        guard let summaries = try? await PerformanceHistoryStore(paths: paths).load(),
            !Task.isCancelled, performanceRefreshRevision == revision else { return }
        performanceSummaries = summaries
    }
}
