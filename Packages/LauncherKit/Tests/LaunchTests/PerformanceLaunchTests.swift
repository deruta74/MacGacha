// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import RuntimeManager
import Synchronization
import Testing
import TestSupport
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct PerformanceLaunchTests {
    @Test(arguments: [false, true], [false, true])
    func startsOnlyWhenEnabledAndAvailable(enabled: Bool, available: Bool) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        try await configure(f, enabled: enabled)
        let tracer = FakeTracer()
        let probes = Mutex(0)
        let manager = f.manager(performanceAvailability: .init {
            probes.withLock { $0 += 1 }
            return available
        }, startPerformanceTrace: tracer.start)
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(probes.withLock { $0 } == (enabled ? 1 : 0))
        #expect(tracer.calls.map(\.pid) == (enabled && available ? [f.gameProcess.identity.pid] : []))
        #expect(await events.values.contains { if case .note(.performanceUnavailable) = $0 { true } else { false } } == (enabled && !available))
        try await f.end(manager)
        await consumer.value
        #expect(try await PerformanceHistoryStore(paths: f.paths).load().isEmpty)
    }

    @Test func dxmtSpawnFailureIsNonfatalAndDoesNotCreateHistory() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        try await configure(f, enabled: true, backend: .dxmt)
        let attempts = Mutex(0)
        let manager = f.manager(performanceAvailability: .init { true }, startPerformanceTrace: { _, _, _ in
            attempts.withLock { $0 += 1 }
            throw LauncherError.io("Synthetic tracer spawn failure")
        })
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(await events.values.contains { if case .note(.performanceUnavailable) = $0 { true } else { false } })
        await manager.markReady(game: "starrail")
        await events.waitForReady()
        try await f.end(manager)
        await consumer.value
        #expect(attempts.withLock { $0 } == 1)
        #expect(try await PerformanceHistoryStore(paths: f.paths).load().isEmpty)
        try await f.assertOriginalRestored()
    }

    enum End: CaseIterable, Sendable { case normal, beforeReady, observerCancelled, watchFailure, short }
    @Test(arguments: End.allCases)
    func joinsTracerBeforeRestoringAndStoresOnlyQualifiedResults(end: End) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        try await configure(f, enabled: true)
        let tracer = FakeTracer(seconds: end == .short ? 29.99 : 31)
        let sawRestore = Mutex(false)
        let hooks = LaunchFileHooks(at: .beforeRestoreRename) {
            #expect(tracer.finishCount == 1)
            sawRestore.withLock { $0 = true }
        }
        let manager = f.manager(hideHooks: hooks, displayProbe: FixedDisplayProbe(gameRefreshHz: 144),
            performanceAvailability: .init { true }, startPerformanceTrace: tracer.start)
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(tracer.calls == [.init(pid: f.gameProcess.identity.pid, cap: 60)])
        if end != .beforeReady {
            await manager.markReady(game: "starrail")
            await events.waitForReady()
        }
        if end == .observerCancelled {
            consumer.cancel(); await consumer.value
            try await f.assertLocksHeld()
            #expect(tracer.finishCount == 0)
        }
        if end == .watchFailure {
            await f.clock.waitForSleep(1, duration: .seconds(3))
            f.inspector.update { $0.failuresRemaining = 1 }
            f.clock.advance(by: .seconds(3))
        } else { try await f.end(manager) }
        try await tracer.finished.wait()
        // Reaping is part of the resource barrier, not a background cleanup.
        try await f.assertHidden()
        try await f.assertLocksHeld()
        #expect(!sawRestore.withLock { $0 })
        tracer.allowFinish.signal()
        if end == .watchFailure {
            await f.clock.waitForSleep(1, duration: .seconds(1))
            f.clock.advance(by: .seconds(1))
            await f.clock.waitForSleep(2, duration: .seconds(3))
            f.inspector.update { $0.processes = []; $0.alive = [] }
            f.clock.advance(by: .seconds(3))
        }
        await consumer.value
        await f.waitForRestore(manager)
        #expect(sawRestore.withLock { $0 })
        try await f.assertOriginalRestored()
        let summary = try await PerformanceHistoryStore(paths: f.paths).load()["starrail"]
        #expect((summary != nil) == (end == .normal || end == .observerCancelled))
        if let summary { #expect(summary.displayRefreshHz == 144) }
    }

    @Test(arguments: [StarRailFrameRateOutcome.applied, .missing])
    func usesConfirmedRegistryCapWhenRendererIsUncapped(outcome: StarRailFrameRateOutcome) async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        try await BlockingIO.run {
            var settings = LaunchSettings.defaults(for: "starrail")
            settings.measurePerformance = true
            settings.frameLimit = nil
            settings.unlockFPS = true
            try LaunchSettingsStore(paths: f.paths).save(settings, for: "starrail")
        }
        f.preparation.report(PreparationOutcome(starRailFrameRate: outcome))
        let tracer = FakeTracer()
        let manager = f.manager(performanceAvailability: .init { true }, startPerformanceTrace: tracer.start)
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        await events.waitForRunning()
        #expect(tracer.calls.first?.cap == (outcome == .applied ? 120 : nil))
        try await f.end(manager)
        await consumer.value
    }

    @Test func confirmedQuitJoinsInFlightStartWithoutEndingTheGame() async throws {
        let f = try await ManagerFixture.make(logsEnabled: false)
        try await configure(f, enabled: true)
        let tracer = FakeTracer(seconds: 31), starting = TestEvent(), allowStart = TestEvent()
        let manager = f.manager(performanceAvailability: .init { true }, startPerformanceTrace: { spawner, pid, cap in
            starting.signal()
            try await allowStart.wait()
            return try await tracer.start(spawner, pid, cap)
        })
        let events = ManagerEvents(), consumer = await f.consume(manager, events: events)
        try await starting.wait()
        let quit = Task { await manager.stopPerformanceMeasurementForQuit() }
        allowStart.signal()
        try await tracer.finished.wait()
        try await f.assertHidden()
        try await f.assertLocksHeld()
        #expect(f.proxy.stops == 0)
        tracer.allowFinish.signal()
        await quit.value
        #expect(tracer.finishCount == 1)
        await events.waitForRunning()
        await manager.markReady(game: "starrail")
        await events.waitForReady()
        try await f.end(manager)
        await consumer.value
        #expect(try await PerformanceHistoryStore(paths: f.paths).load().isEmpty)
        #expect(tracer.finishCount == 1)
    }

    @Test func reattachDoesNotStartOrStoreATraceEvenIfSettingIsOn() async throws {
        let f = try await ManagerFixture.make()
        var settings = LaunchSettings.defaults(for: "starrail")
        settings.measurePerformance = true
        _ = try await f.saveSnapshot(state: .running, processes: [f.gameProcess.identity], hudOptions: settings)
        let tracer = FakeTracer()
        let manager = f.manager(performanceAvailability: .init {
            Issue.record("Reattachment must not even probe tracer availability")
            return true
        }, startPerformanceTrace: tracer.start)
        _ = await manager.reattachAll()
        try await f.end(manager)
        await f.waitForRestore(manager)
        #expect(tracer.calls.isEmpty)
        #expect(try await PerformanceHistoryStore(paths: f.paths).load().isEmpty)
    }

    private func configure(_ f: ManagerFixture, enabled: Bool, backend: RuntimeBackend = .d3dmetal) async throws {
        try await BlockingIO.run {
            var settings = LaunchSettings.defaults(for: "starrail")
            settings.backend = backend
            settings.measurePerformance = enabled
            try LaunchSettingsStore(paths: f.paths).save(settings, for: "starrail")
        }
    }
}

private final class FakeTracer: Sendable {
    struct Call: Equatable { let pid: Int32; let cap: Int? }

    private let starts = Mutex<[Call]>([])
    let finished = TestEvent()
    let allowFinish = TestEvent()
    private let didFinish = Mutex(0)
    var finishCount: Int { didFinish.withLock { $0 } }
    private let seconds: Double

    init(seconds: Double = 0) {
        self.seconds = seconds
        if seconds == 0 { allowFinish.signal() }
    }

    var calls: [Call] { starts.withLock { $0 } }

    func start(_ spawner: any ProcessSpawner, _ pid: Int32, _ cap: Int?) async throws -> PerformanceTrace {
        starts.withLock { $0.append(Call(pid: pid, cap: cap)) }
        return PerformanceTrace {
            self.finished.signal()
            _ = try? await self.allowFinish.wait()
            self.didFinish.withLock { $0 += 1 }
            return PerformanceTraceResult(summary: self.seconds == 0 ? nil : PerformanceTests.summary(seconds: self.seconds, cap: cap),
                exitReason: .signal(SIGTERM))
        }
    }
}
