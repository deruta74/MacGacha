// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import LauncherCore
import Synchronization

public struct PerformanceTracerAvailability: Sendable {
    private let probe: @Sendable () -> Bool

    public init() { probe = { Self.isExecutable(SystemPerformanceTracer.executable) } }
    public init(probe: @escaping @Sendable () -> Bool) { self.probe = probe }

    func isAvailable() async -> Bool { (try? await BlockingIO.run { probe() }) ?? false }

    static func isExecutable(_ executable: URL) -> Bool {
        var info = stat()
        return lstat(executable.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(executable.path, X_OK) == 0
    }
}

package struct PerformanceTrace: Sendable {
    let finish: @Sendable () async -> PerformanceTraceResult
}

package struct PerformanceTraceResult: Sendable {
    enum ExitReason: Equatable, Sendable {
        case exit(Int32), signal(Int32), unavailable

        var label: String {
            switch self {
            case .exit(let code): "exit:\(code)"
            case .signal(let signal): "signal:\(signal)"
            case .unavailable: "unavailable"
            }
        }
    }

    let summary: PerformanceSummary?
    let exitReason: ExitReason
}

package enum SystemPerformanceTracer {
    static let executable = URL(fileURLWithPath: "/usr/bin/metalperftrace")
    package typealias Start = @Sendable (any ProcessSpawner, Int32, Int?) async throws -> PerformanceTrace

    package static func start(_ spawner: any ProcessSpawner, _ pid: Int32, _ cap: Int?) async throws -> PerformanceTrace {
        guard pid > 0 else { throw LauncherError.io("No game PID to trace") }
        return try await BlockingIO.run {
            var descriptors: [Int32] = [-1, -1]
            guard pipe(&descriptors) == 0 else { throw LauncherError.io("Cannot create tracer pipe") }
            // Keep both endpoints off stdio even if the app was launched with a
            // standard descriptor closed. Temporary endpoints never leave setup.
            defer { for descriptor in descriptors { close(descriptor) } }
            let reader = fcntl(descriptors[0], F_DUPFD_CLOEXEC, 3)
            guard reader >= 0 else { throw LauncherError.io("Cannot configure tracer pipe") }
            let writer = fcntl(descriptors[1], F_DUPFD_CLOEXEC, 3)
            var handedOff = false
            defer { if !handedOff { close(reader) }; if writer >= 0 { close(writer) } }
            let flags = fcntl(reader, F_GETFL)
            guard writer >= 0, flags >= 0, fcntl(reader, F_SETFL, flags | O_NONBLOCK) != -1 else {
                throw LauncherError.io("Cannot configure tracer pipe")
            }
            let child = try spawner.spawn(executable, arguments: ["listen", "--json", "--interval", "1", "--pid", String(pid)],
                environment: [:], currentDirectory: URL(fileURLWithPath: "/", isDirectory: true),
                output: .stdoutPipe(ProcessOutputPipe(descriptor: writer)))
            let stop = Mutex(false)
            let worker = Task.detached {
                // The child and the reader may outlive the caller's task.
                // Only this worker signals or waits for the recorded child.
                try await BlockingIO.run { collect(reader: reader, child: child, pid: pid, cap: cap, stop: stop) }
            }
            handedOff = true
            return PerformanceTrace {
                stop.withLock { $0 = true }
                // The detached task is never cancelled by an observer.
                return (try? await worker.value) ?? PerformanceTraceResult(summary: nil, exitReason: .unavailable)
            }
        }
    }

    private static func collect(reader: Int32, child: ProcessIdentity, pid: Int32, cap: Int?,
        stop: borrowing Mutex<Bool>) -> PerformanceTraceResult {
        defer { close(reader) }
        var parser = PerformanceTraceParser(pid: pid)
        var buffer = [UInt8](repeating: 0, count: 16 << 10)
        var eof = false, ioFailed = false
        var exit: PerformanceTraceResult.ExitReason?
        let clock = ContinuousClock()
        var deadline: ContinuousClock.Instant?
        var groupKillSent = false
        while true {
            if exit == nil { exit = reap(child, options: WNOHANG) }
            if deadline == nil, exit != nil || stop.withLock({ $0 }) || ioFailed {
                // An unreaped direct child still owns this PID. Never signal
                // it after waitpid relinquishes that ownership. A helper that
                // retains stdout is handled group-only at the drain deadline.
                if exit == nil { signal(SIGTERM, to: child) }
                deadline = clock.now.advanced(by: .seconds(2))
            }
            if exit != nil, eof { break }
            if let shutdownDeadline = deadline, clock.now >= shutdownDeadline {
                if exit == nil {
                    signal(SIGKILL, to: child)
                    exit = reap(child, options: 0)
                }
                if !eof, !groupKillSent {
                    // Reaping retires the leader PID, but the group remains
                    // ours while an inherited writer keeps this pipe open.
                    signalGroup(SIGKILL, group: child.pid)
                    groupKillSent = true
                    deadline = clock.now.advanced(by: .seconds(2))
                    continue
                }
                break
            }
            if !eof {
                let count = buffer.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
                if count > 0 {
                    parser.append(Data(buffer.prefix(count)))
                    continue
                }
                if count == 0 { eof = true; continue }
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK {
                    ioFailed = true; eof = true; continue
                }
            }
            // A poll wakes as soon as data arrives, but cannot strand a
            // shutdown behind a quiet pipe or an inherited writer.
            var readiness = pollfd(fd: eof ? -1 : reader, events: Int16(POLLIN), revents: 0)
            _ = poll(&readiness, 1, 50)
        }
        return PerformanceTraceResult(summary: parser.finish(refreshHz: nil, cap: cap, interrupted: !eof || ioFailed),
            exitReason: exit ?? .unavailable)
    }

    private static func signal(_ number: Int32, to child: ProcessIdentity) {
        if kill(-child.pid, number) == -1 { _ = kill(child.pid, number) }
    }

    private static func signalGroup(_ number: Int32, group: Int32) {
        _ = kill(-group, number)
    }

    private static func reap(_ child: ProcessIdentity, options: Int32) -> PerformanceTraceResult.ExitReason? {
        var status: Int32 = 0
        while true {
            let result = waitpid(child.pid, &status, options)
            if result == 0 { return nil }
            if result == child.pid {
                let signal = status & 0x7f
                if signal == 0x7f { continue } // A traced stop is not an exit.
                return signal == 0 ? .exit((status >> 8) & 0xff) : .signal(signal)
            }
            if errno != EINTR { return .unavailable }
        }
    }
}
