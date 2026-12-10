// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Synchronization
import LauncherCore
import Testing
@testable import Launch

@Suite(.timeLimit(.minutes(1))) struct PerformanceTracerTests {
    @Test(arguments: [false, true]) func reapsOwnedChildAfterTermOrKill(ignoreTerm: Bool) async throws {
        let temp = try await BlockingIO.run { try ManagerTemporaryDirectory() }
        let fs = try ContainedFileSystem(root: temp.url)
        let ready = try SafeRelativePath("ready")
        let pid: Int32 = 9999
        let payload = String(decoding: try PerformanceTests.fixture(pid: pid), as: UTF8.self)
        let termHandler = ignoreTerm ? "" : #"printf "%s" "$2"; exit 0"#
        let spawner = TraceProcessSpy(script: """
            trap '\(termHandler)' TERM
            printf '%s' "$2" >&2
            \(ignoreTerm ? #"printf '%s' "$2""# : ":")
            printf ready > "$1"
            \(ignoreTerm ? "exec /bin/sleep 60" : "while :; do :; done")
            """, scriptArguments: [ready.resolved(against: temp.url).path, payload])
        let trace = try await SystemPerformanceTracer.start(spawner, pid, 60)
        let result = try await finishAfterReady(trace, fs: fs, ready: ready)
        #expect(result.exitReason == (ignoreTerm ? .signal(SIGKILL) : .exit(0)))
        #expect(result.summary?.averageFPS == 60)
        #expect(result.summary?.measuredSeconds == 30)
        #expect(result.summary?.displayRefreshHz == nil)
        #expect(result.summary?.frameCap == 60)
        let spawn = try #require(spawner.call.withLock { $0 })
        #expect(spawn.executable.path == "/usr/bin/metalperftrace")
        #expect(spawn.arguments == ["listen", "--json", "--interval", "1", "--pid", String(pid)])
        #expect(spawn.environment.isEmpty)
        #expect(try await BlockingIO.run { try OwnedSessionChild.systemStatus(spawn.identity) } == .exited(nil))
    }

    @Test func stderrIsDiscardedRatherThanParsed() async throws {
        let temp = try await BlockingIO.run { try ManagerTemporaryDirectory() }
        let fs = try ContainedFileSystem(root: temp.url)
        let ready = try SafeRelativePath("ready")
        let spawner = TraceProcessSpy(script: #"trap '' TERM; printf '%s' "$1" >&2; printf ready > "$2""#,
            scriptArguments: [String(decoding: try PerformanceTests.fixture(pid: 123), as: UTF8.self), ready.resolved(against: temp.url).path])
        let trace = try await SystemPerformanceTracer.start(spawner, 123, nil)
        let result = try await finishAfterReady(trace, fs: fs, ready: ready)
        #expect(result.exitReason == .exit(0))
        #expect(result.summary == nil)
    }

    @Test func reapedLeaderCannotLeaveAHelperInItsOwnedProcessGroup() async throws {
        let temp = try await BlockingIO.run { try ManagerTemporaryDirectory() }
        let fs = try ContainedFileSystem(root: temp.url)
        let marker = try SafeRelativePath("helper-ready")
        let ready = try SafeRelativePath("helper-pid")
        let payload = String(decoding: try PerformanceTests.fixture(pid: 123), as: UTF8.self)
        let spawner = TraceProcessSpy(script: """
            ( trap '' HUP TERM; printf ready > "$1"; exec /bin/sleep 60 ) &
            helper=$!
            while [ ! -f "$1" ]; do :; done
            printf '%s' "$helper" > "$2"
            printf '%s' "$3"
            exit 0
            """, scriptArguments: [marker.resolved(against: temp.url).path,
                ready.resolved(against: temp.url).path, payload])
        let trace = try await SystemPerformanceTracer.start(spawner, 123, nil)
        let spawn = try #require(spawner.call.withLock { $0 })
        defer { _ = kill(-spawn.identity.pid, SIGKILL) }

        let result = try await finishAfterReady(trace, fs: fs, ready: ready)

        #expect(result.exitReason == .exit(0))
        #expect(result.summary?.truncated == false)
        #expect(try await processGroupDisappears(spawn.identity.pid))
    }

    private func finishAfterReady(_ trace: PerformanceTrace, fs: ContainedFileSystem, ready: SafeRelativePath) async throws -> PerformanceTraceResult {
        do {
            let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(5))
            while try await BlockingIO.run({ try fs.itemType(at: ready) }) != .regularFile {
                guard clock.now < deadline else { throw LauncherError.io("Synthetic tracer did not become ready") }
                try await clock.sleep(for: .milliseconds(10))
            }
        } catch { _ = await trace.finish(); throw error }
        return await trace.finish()
    }

    private func processGroupDisappears(_ group: Int32) async throws -> Bool {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
        while true {
            errno = 0
            if kill(-group, 0) == -1, errno == ESRCH { return true }
            if clock.now >= deadline { return false }
            try await clock.sleep(for: .milliseconds(10))
        }
    }
}

private final class TraceProcessSpy: ProcessSpawner, Sendable {
    struct Call: Sendable {
        let identity: ProcessIdentity
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
    }

    let call = Mutex<Call?>(nil)
    let script: String
    let scriptArguments: [String]

    init(script: String, scriptArguments: [String]) {
        self.script = script
        self.scriptArguments = scriptArguments
    }

    func spawn(_ executable: URL, arguments: [String], environment: [String: String],
        currentDirectory: URL, output: ProcessOutput) throws -> ProcessIdentity {
        let child = try SystemProcessSpawner().spawn(URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "trace-fixture"] + scriptArguments,
            environment: environment, currentDirectory: currentDirectory, output: output)
        call.withLock { $0 = Call(identity: child, executable: executable, arguments: arguments, environment: environment) }
        return child
    }
}
