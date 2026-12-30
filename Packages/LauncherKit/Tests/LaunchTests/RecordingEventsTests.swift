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

    @Test func browserWaitRequiresTheSameHelperAfterTheGameWasSeen() {
        let lines = Mutex<[String]>([])
        let events = RecordingEvents { line in lines.withLock { $0.append(line) } }
        let game = ProcessIdentity(pid: 12, startTime: 34)
        let player = InspectedProcess(identity: game, executablePath: "/game/Game.exe", arguments: [])
        func browser(_ start: UInt64) -> InspectedProcess {
            InspectedProcess(identity: ProcessIdentity(pid: 42, startTime: start), executablePath: "/runtime/wine",
                arguments: ["C:\\private\\ZFGameBrowser.exe", "--private"])
        }
        let other = InspectedProcess(identity: .init(pid: 43, startTime: 55), executablePath: "/runtime/wine",
            arguments: ["other.exe", "ZFGameBrowser.exe"])
        func observe(_ time: Double, _ processes: [InspectedProcess], playing: Bool = false) {
            events.observe(processes, games: playing ? [game] : [], at: Date(timeIntervalSince1970: time))
        }
        func waits() -> [String] { lines.withLock { $0.filter { $0.contains("still present") } } }
        observe(1, [browser(1)])
        observe(17, [browser(1)])
        observe(18, [player, browser(1)], playing: true)
        observe(20, [browser(1)])
        observe(36, [browser(2)]) // PID reuse starts a new interval.
        observe(48, [player, browser(2)], playing: true)
        observe(64, [other])
        observe(80, [other])
        observe(81, [browser(2)])
        observe(95, [browser(2)])
        #expect(waits().isEmpty)
        observe(96, [browser(2)])
        observe(117, [browser(2)])
        #expect(waits() == ["ZFGameBrowser still present after 15 seconds without a game process"])
        #expect(!lines.withLock { $0.joined().contains("private") })
    }

    @Test func automaticWineDebuggerWaitIsIndependentOfBrowserAndExcludesInteractiveDebuggers() {
        let lines = Mutex<[String]>([])
        let events = RecordingEvents { line in lines.withLock { $0.append(line) } }
        let player = InspectedProcess(identity: .init(pid: 1, startTime: 1), executablePath: "/game/Game.exe", arguments: [])
        let browser = InspectedProcess(identity: .init(pid: 2, startTime: 2), executablePath: "/runtime/wine",
            arguments: ["ZFGameBrowser.exe"])
        func debugger(_ start: UInt64, _ argv: [String]) -> InspectedProcess {
            InspectedProcess(identity: .init(pid: 3, startTime: start), executablePath: "/runtime/wine", arguments: argv)
        }
        func observe(_ time: Double, _ process: InspectedProcess, playing: Bool = false) {
            let current = playing ? [player, browser, process] : [browser, process]
            events.observe(current, games: playing ? [player.identity] : [], at: Date(timeIntervalSince1970: time))
        }
        let automatic = ["winedbg", "--auto", "76", "36", "private-argument"]
        observe(0, debugger(1, automatic), playing: true)
        observe(5, debugger(1, automatic))
        observe(20, debugger(2, automatic))
        observe(21, debugger(2, ["winedbg", "private-argument"]))
        observe(41, debugger(2, ["winedbg", "private-argument"]))
        observe(43, debugger(3, ["other.exe", "--auto", "winedbg"]))
        observe(65, debugger(3, ["other.exe", "--auto", "winedbg"]))
        observe(66, debugger(4, automatic))
        observe(80, debugger(4, automatic))
        #expect(!lines.withLock { $0.contains { $0.hasPrefix("Wine debugger still present") } })
        observe(81, debugger(4, automatic))
        observe(99, debugger(5, [#"C:\windows\system32\WINEDBG.EXE"#, "--auto", "81", "13"]))
        observe(120, debugger(5, [#"C:\windows\system32\WINEDBG.EXE"#, "--auto", "81", "13"]))
        let messages = lines.withLock { $0 }
        #expect(messages.filter { $0 == RecordingEvents.browserWait }.count == 1)
        #expect(messages.filter { $0 == "Wine debugger still present after 15 seconds without a game process" }.count == 1)
        #expect(!messages.joined().contains("private-argument"))
    }

    @Test func aRendererCanOutliveTheFirstBrowserHelper() {
        let lines = Mutex<[String]>([])
        let events = RecordingEvents { message in lines.withLock { $0.append(message) } }
        func running(_ pid: Int32, _ image: String) -> InspectedProcess {
            InspectedProcess(identity: .init(pid: pid, startTime: 20), executablePath: "/runtime/wine",
                arguments: [image])
        }
        let game = running(12, "Game.exe")
        let first = running(20, "ZFGameBrowser.exe"), renderer = running(21, "ZFGameBrowser.exe")
        func time(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
        events.observe([game, first], games: [game.identity], at: time(0))
        events.observe([first], games: [], at: time(1))
        events.observe([first, renderer], games: [], at: time(6))
        events.observe([renderer], games: [], at: time(21))
        #expect(lines.withLock { $0.filter { $0 == RecordingEvents.browserWait }.count } == 1)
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
