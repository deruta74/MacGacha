// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import DownloadEngine
import Foundation
import LauncherCore
import Synchronization

/// Recorder startup may finish after the launch has moved on. Admission and
/// lifecycle posts never join its I/O, even when the files are being restored.
final class LaunchRecordingAttempt: Sendable {
    final class Notice: Sendable {
        private let sent = Mutex(false)
        private let log: EventLog
        private let game: String
        init(log: EventLog, game: String) { self.log = log; self.game = game }
        func post(_ reason: String) {
            let first = sent.withLock { sent in
                guard !sent else { return false }
                sent = true
                return true
            }
            if first { log.post(.warning, "recording", "Recording unavailable or stopped", metadata: ["game": game, "reason": reason]) }
        }
    }

    private struct Line {
        let text: String
        let time: Date
        let networkOnly: Bool

        func post(to recorder: LaunchRecorder) {
            if !networkOnly || recorder.plan?.topics.contains(.network) == true {
                recorder.append(line: text, at: time)
            }
        }
    }

    private struct End {
        let reason: String
        var at: Date? = nil
        var seconds: Double? = nil
        var estimatedExit: Date? = nil
    }

    private struct State {
        var recorder: LaunchRecorder?
        var opening = true
        var end: End?
        var lines: [Line] = []
        var eventSource: RecordingEventSource?
        var initialProcesses: ([InspectedProcess], [ProcessIdentity], Date)?
    }

    private let state = Mutex(State())
    private let notice: Notice
    private let now: @Sendable () -> Date
    private let closed: @Sendable (LaunchRecorder) -> Void

    init(notice: Notice, now: @escaping @Sendable () -> Date, closed: @escaping @Sendable (LaunchRecorder) -> Void) {
        self.notice = notice
        self.now = now
        self.closed = closed
    }

    func opened(_ recorder: LaunchRecorder?) {
        let end = state.withLock { state in
            state.opening = false
            state.recorder = recorder
            if let recorder {
                for line in state.lines { line.post(to: recorder) }
                if state.end == nil, let source = state.eventSource {
                    recorder.startEvents(source)
                    if let (processes, games, date) = state.initialProcesses {
                        recorder.observeProcesses(processes, games: games, at: date)
                    }
                }
            }
            state.initialProcesses = nil
            state.eventSource = nil
            state.lines.removeAll()
            return state.end
        }
        if let recorder, let end { finish(recorder, end: end) }
    }

    func append(_ text: String, networkOnly: Bool = false) {
        let line = Line(text: String(text.prefix(1024)), time: now(), networkOnly: networkOnly)
        state.withLock { state in
            guard state.end == nil else { return }
            if let recorder = state.recorder { line.post(to: recorder) }
            else if state.opening, state.lines.count < 64 { state.lines.append(line) }
        }
    }

    func admitForSpawn() -> (LaunchRecorder, InstallLock)? {
        let (admitted, opening) = state.withLock { state -> ((LaunchRecorder, InstallLock)?, Bool) in
            if let recorder = state.recorder, let pin = recorder.pinForSession() { return ((recorder, pin), false) }
            if state.opening { state.end = End(reason: "notReady") }
            return (nil, state.opening)
        }
        if opening { notice.post("notReady") }
        return admitted
    }

    func startEvents(_ source: @escaping RecordingEventSource) {
        state.withLock { state in
            guard state.end == nil else { return }
            if let recorder = state.recorder { recorder.startEvents(source) }
            else if state.opening { state.eventSource = source }
        }
    }

    func observeProcesses(_ processes: [InspectedProcess], games: [ProcessIdentity], at date: Date, source: @escaping RecordingEventSource) {
        state.withLock { state in
            guard state.end == nil else { return }
            if let recorder = state.recorder {
                recorder.startEvents(source)
                recorder.observeProcesses(processes, games: games, at: date)
            } else if state.opening {
                state.eventSource = source
                state.initialProcesses = (processes.prefix(256).map {
                    InspectedProcess(identity: $0.identity, executablePath: $0.executablePath, arguments: [])
                }, Array(games.prefix(256)), date)
            }
        }
    }

    var activeRecorder: LaunchRecorder? { state.withLock { $0.end == nil ? $0.recorder : nil } }

    var wineLogURL: URL? { state.withLock { $0.recorder?.directory.appendingPathComponent("wine.log") } }

    func finish(reason: String, at: Date? = nil, playSeconds: Double? = nil, estimatedExit: Date? = nil) {
        let end = End(reason: reason, at: at, seconds: playSeconds, estimatedExit: estimatedExit)
        let recorder = state.withLock { state -> LaunchRecorder? in
            guard state.end == nil else { return nil }
            state.end = end
            return state.recorder
        }
        if let recorder { finish(recorder, end: end) }
    }

    private func finish(_ recorder: LaunchRecorder, end: End) {
        recorder.finish(reason: end.reason, at: end.at, playSeconds: end.seconds, estimatedExit: end.estimatedExit)
        closed(recorder)
    }
}
