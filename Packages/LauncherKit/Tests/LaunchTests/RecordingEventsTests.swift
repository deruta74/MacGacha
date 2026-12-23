// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import Synchronization
import TestSupport
import Testing
@testable import Launch

struct RecordingEventsTests {
    @MainActor @Test func hardwareObserverIsOffMainWhileRefreshIsBlocked() async throws {
        let started = TestEvent(), release = TestEvent()
        let task = SystemRecordingEvents.startHardwareObserver {
            #expect(pthread_main_np() == 0)
            started.signal()
            try? await release.wait()
        }
        defer { release.signal(); task.cancel() }
        try await started.wait()
        #expect(pthread_main_np() != 0)
        release.signal()
        await task.value
    }

    @MainActor @Test func cancellationTearsDownThePowerSourceOnMain() async throws {
        let registered = TestEvent()
        let calls = Mutex<[String]>([])
        let observer = Task {
            await SystemRecordingEvents.observe({ _ in }, registerPower: { refresh in
                #expect(pthread_main_np() != 0)
                calls.withLock { $0.append("registered") }
                refresh()
                registered.signal()
                return {
                    #expect(pthread_main_np() != 0)
                    calls.withLock { $0.append("removed") }
                }
            })
        }
        defer { observer.cancel() }
        try await registered.wait()
        observer.cancel()
        await observer.value
        #expect(calls.withLock { $0 } == ["registered", "removed"])
    }

    @Test func recordsInitialStateAndChangesOnce() {
        let lines = Mutex<[String]>([])
        let events = RecordingEvents(now: { Date(timeIntervalSince1970: 1_800_000_000) }) { line in lines.withLock { $0.append(line) } }
        let signals: [RecordingEvent] = [
            .thermal("nominal"), .lowPower(false), .power("AC"), .displayAsleep(false),
            .display("1920x1080 60 Hz"), .audio("built-in 2 channels"), .frontmost(nil),
            .thermal("serious"), .lowPower(true), .power("battery"), .displayAsleep(true),
            .display("3840x2160 120 Hz"), .audio("USB 8 channels"),
        ]
        for signal in signals {
            events.receive(signal)
            events.receive(signal)
        }
        events.finish()
        events.receive(.thermal("critical"))
        #expect(lines.withLock { $0 } == [
            "thermal nominal", "low power mode off", "power AC", "display awake",
            "main display 1920x1080 60 Hz", "default audio built-in 2 channels", "game frontmost no",
            "thermal serious", "low power mode on", "power battery", "display asleep",
            "main display 3840x2160 120 Hz", "default audio USB 8 channels",
        ])
    }

    @Test func recordsOnlySessionProcessesAndGameFocus() {
        let lines = Mutex<[String]>([])
        let events = RecordingEvents(now: { Date(timeIntervalSince1970: 1_800_000_000) }) { line in lines.withLock { $0.append(line) } }
        let game = ProcessIdentity(pid: 42, startTime: 123)
        let process = InspectedProcess(identity: game, executablePath: "/install/Game.exe",
            arguments: ["Game.exe", "private arguments"])
        events.receive(.frontmost(999))
        events.observe([process], games: [game])
        events.observe([process], games: [game])
        events.receive(.frontmost(42))
        events.observe([], games: [])
        #expect(lines.withLock { $0 } == [
            "game frontmost no", "process appeared Game.exe pid=42 start=123 game=yes seen=1800000000.0",
            "game frontmost yes", "process exited Game.exe pid=42 start=123 game=yes seen=1800000000.0", "game frontmost no",
        ])
    }
}
