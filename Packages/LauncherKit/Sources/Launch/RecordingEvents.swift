// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import CoreAudio
import CoreGraphics
import Dispatch
import IOKit.ps
import LauncherCore
import Synchronization

package enum RecordingEvent: Sendable {
    case thermal(String), lowPower(Bool), power(String), displayAsleep(Bool)
    case display(String), audio(String), frontmost(Int32?)
}

package typealias RecordingEventSource = @Sendable (@escaping @Sendable (RecordingEvent) -> Void) async -> Void

final class RecordingEvents: Sendable {
    static let browserWait = "ZFGameBrowser still present after 15 seconds without a game process"
    static let debuggerWait = "Wine debugger still present after 15 seconds without a game process"

    private enum Helper: String {
        case browser = "ZFGameBrowser.exe"
        case debugger = "winedbg.exe"

        static func identify(_ process: InspectedProcess) -> Self? {
            if SessionWatcher.isGame(process, name: "zfgamebrowser.exe") { return .browser }
            // An interactive debugging session is not Wine's crash handler.
            if process.arguments.dropFirst().first == "--auto",
                SessionWatcher.isGame(process, name: "winedbg") || SessionWatcher.isGame(process, name: "winedbg.exe") {
                return .debugger
            }
            return nil
        }
    }

    private struct Process {
        let name: String
        let helper: Helper?
        let isGame: Bool
        let seenAt: Date

        func line(_ action: String, identity: ProcessIdentity) -> String {
            "process \(action) \(name) pid=\(identity.pid) start=\(identity.startTime) game=\(isGame ? "yes" : "no") seen=\(seenAt.timeIntervalSince1970)"
        }
    }

    private struct State {
        var finished = false
        var processes: [ProcessIdentity: Process] = [:]
        var frontmost: Int32?
        var focusKnown = false
        var lastObservation: Date?
        var latest: [String: String] = [:]
        var sawGame = false
        var waiting: [ProcessIdentity: (helper: Helper, since: Date)] = [:]
        var reported = Set<Helper>()

        /// Missing the game in a scan never proves exit or changes supervision.
        mutating func helperWaits(playing: Bool, at date: Date) -> [String] {
            if playing {
                sawGame = true
                waiting.removeAll()
                return []
            }
            guard sawGame else { return [] }
            // Renderers can outlive the parent. Track each generation but
            // report only once per helper type, even if several survive.
            var current: [ProcessIdentity: (helper: Helper, since: Date)] = [:]
            var messages: [String] = []
            for (identity, process) in processes {
                guard let helper = process.helper, !reported.contains(helper) else { continue }
                if let prior = waiting[identity], prior.helper == helper {
                    if date.timeIntervalSince(prior.since) >= 15 {
                        reported.insert(helper)
                        messages.append(helper == .browser ? RecordingEvents.browserWait : RecordingEvents.debuggerWait)
                    } else { current[identity] = prior }
                } else { current[identity] = (helper, date) }
            }
            waiting = current
            return messages.sorted()
        }

        mutating func focus() -> String? {
            guard focusKnown else { return nil }
            let focused = processes.contains { $0.key.pid == frontmost && $0.value.isGame }
            return change("game frontmost", focused ? "yes" : "no")
        }

        mutating func change(_ kind: String, _ value: String) -> String? {
            guard latest.updateValue(value, forKey: kind) != value else { return nil }
            return "\(kind) \(value)"
        }
    }

    private let state = Mutex(State())
    private let post: @Sendable (String) -> Void
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = Date.init, post: @escaping @Sendable (String) -> Void) {
        self.now = now
        self.post = post
    }

    func receive(_ event: RecordingEvent) {
        state.withLock { state in
            guard !state.finished else { return }
            let line: String?
            switch event {
            case .thermal(let value): line = state.change("thermal", value)
            case .lowPower(let value): line = state.change("low power mode", value ? "on" : "off")
            case .power(let value): line = state.change("power", value)
            case .displayAsleep(let value): line = state.change("display", value ? "asleep" : "awake")
            case .display(let value): line = state.change("main display", value)
            case .audio(let value): line = state.change("default audio", value)
            case .frontmost(let pid):
                state.frontmost = pid
                state.focusKnown = true
                line = state.focus()
            }
            if let line { post(line) }
        }
    }

    /// A MacGacha runtime process using this prefix shares the game's
    /// wineserver and is part of the session. Other prefix matches require a
    /// recorded identity or an executable contained by the installation.
    static func eligible(_ processes: [InspectedProcess], session: LaunchSession, runtimes: URL) -> [InspectedProcess] {
        guard !processes.isEmpty else { return [] }
        let owned = Set(session.processes)
        let roots = [runtimes, session.installRoot].map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        return processes.filter { process in
            if owned.contains(process.identity) { return true }
            guard process.executablePath.hasPrefix("/"), !process.executablePath.utf8.contains(0) else { return false }
            let components = URL(fileURLWithPath: process.executablePath)
                .resolvingSymlinksInPath().standardizedFileURL.pathComponents
            return roots.contains { components.count > $0.count && components.starts(with: $0) }
        }
    }

    /// Only pass the watcher's prefix and identity verified process set.
    func observe(_ processes: [InspectedProcess], games: Set<ProcessIdentity>, at date: Date? = nil) {
        let seenAt = date ?? now()
        state.withLock { state in
            guard !state.finished, state.lastObservation.map({ $0 <= seenAt }) ?? true else { return }
            state.lastObservation = seenAt
            let current = Dictionary(processes.prefix(256).map { process in
                let leaf = process.executablePath.split(separator: "/").last ?? "unknown"
                // Only publish known image names, never command arguments.
                let helper = Helper.identify(process)
                let name = helper?.rawValue ?? String(leaf.prefix(128))
                return (process.identity, Process(name: name, helper: helper, isGame: games.contains(process.identity), seenAt: seenAt))
            }, uniquingKeysWith: { first, _ in first })
            for (identity, process) in state.processes.sorted(by: { $0.key.pid < $1.key.pid }) where current[identity] == nil {
                post(process.line("exited", identity: identity))
            }
            for (identity, process) in current.sorted(by: { $0.key.pid < $1.key.pid }) where state.processes[identity] == nil {
                post(process.line("appeared", identity: identity))
            }
            state.processes = current
            for message in state.helperWaits(playing: !games.isEmpty, at: seenAt) { post(message) }
            if let line = state.focus() { post(line) }
        }
    }

    func finish() { state.withLock { $0.finished = true } }
}

enum SystemRecordingEvents {
    private enum Signal: Sendable { case refresh, asleep, awake, focus }

    private static let hardwareQueue = DispatchQueue(label: "MacGacha.recording.hardware", qos: .utility)

    static func startHardwareObserver(_ observe: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task.detached(executorPreference: hardwareQueue, priority: .utility) { await observe() }
    }

    typealias PowerRegistration = @MainActor (@escaping @Sendable () -> Void) -> (@MainActor () -> Void)

    @MainActor static func observe(_ emit: @escaping @Sendable (RecordingEvent) -> Void) async {
        await observe(emit, registerPower: registerPowerNotifications)
    }

    @MainActor static func observe(_ emit: @escaping @Sendable (RecordingEvent) -> Void,
        registerPower: PowerRegistration) async {
        let (signals, continuation) = AsyncStream.makeStream(of: Signal.self, bufferingPolicy: .bufferingNewest(64))
        let (hardwareUpdates, requestHardware) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let workspace = NSWorkspace.shared
        let workspaceCenter = workspace.notificationCenter
        let center = NotificationCenter.default
        let registrations: [(NotificationCenter, Notification.Name, Signal)] = [
            (center, ProcessInfo.thermalStateDidChangeNotification, .refresh),
            (center, .NSProcessInfoPowerStateDidChange, .refresh),
            (center, NSApplication.didChangeScreenParametersNotification, .refresh),
            (workspaceCenter, NSWorkspace.didActivateApplicationNotification, .focus),
            (workspaceCenter, NSWorkspace.screensDidSleepNotification, .asleep),
            (workspaceCenter, NSWorkspace.screensDidWakeNotification, .awake),
        ]
        let observers = registrations.map { center, name, signal in
            (center, center.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield(signal) })
        }
        let stopPower = registerPower { requestHardware.yield(()) }
        let hardware = startHardwareObserver {
            await observeHardware(hardwareUpdates, request: requestHardware, emit: emit)
        }
        defer {
            stopPower()
            for (center, observer) in observers { center.removeObserver(observer) }
            requestHardware.finish()
            hardware.cancel()
        }

        emit(.frontmost(workspace.frontmostApplication?.processIdentifier))
        requestHardware.yield(())
        for await signal in signals {
            guard !Task.isCancelled else { break }
            switch signal {
            case .asleep: emit(.displayAsleep(true))
            case .awake: emit(.displayAsleep(false))
            case .refresh: requestHardware.yield(())
            case .focus: emit(.frontmost(workspace.frontmostApplication?.processIdentifier))
            }
        }
    }

    private static func observeHardware(_ updates: AsyncStream<Void>, request: AsyncStream<Void>.Continuation,
        emit: @escaping @Sendable (RecordingEvent) -> Void) async {
        let refresh: @Sendable () -> Void = { request.yield(()) }
        let audioBlock: AudioObjectPropertyListenerBlock = { _, _ in refresh() }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var defaultOutput = address(kAudioHardwarePropertyDefaultOutputDevice)
        var streamConfig = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        AudioObjectAddPropertyListenerBlock(system, &defaultOutput, hardwareQueue, audioBlock)
        var observedDevice = AudioObjectID(kAudioObjectUnknown)
        defer {
            AudioObjectRemovePropertyListenerBlock(system, &defaultOutput, hardwareQueue, audioBlock)
            if observedDevice != kAudioObjectUnknown {
                AudioObjectRemovePropertyListenerBlock(observedDevice, &streamConfig, hardwareQueue, audioBlock)
            }
        }

        emit(.displayAsleep(CGDisplayIsAsleep(CGMainDisplayID()) != 0))
        for await _ in updates {
            guard !Task.isCancelled else { break }
            let thermal = switch ProcessInfo.processInfo.thermalState {
            case .nominal: "nominal"
            case .fair: "fair"
            case .serious: "serious"
            case .critical: "critical"
            @unknown default: "unknown"
            }
            emit(.thermal(thermal))
            emit(.lowPower(ProcessInfo.processInfo.isLowPowerModeEnabled))
            if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
                let power = switch source {
                case kIOPSACPowerValue: "AC"
                case kIOPSBatteryPowerValue: "battery"
                case "UPS Power": "UPS"
                default: "unknown"
                }
                emit(.power(power))
            }
            if let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()) {
                emit(.display("\(mode.pixelWidth)x\(mode.pixelHeight) \(mode.refreshRate) Hz"))
            }
            let device = audioValue(system, &defaultOutput) ?? kAudioObjectUnknown
            if device != observedDevice {
                if observedDevice != kAudioObjectUnknown {
                    AudioObjectRemovePropertyListenerBlock(observedDevice, &streamConfig, hardwareQueue, audioBlock)
                }
                observedDevice = device
                if device != kAudioObjectUnknown {
                    AudioObjectAddPropertyListenerBlock(device, &streamConfig, hardwareQueue, audioBlock)
                }
            }
            emit(.audio(audioDescription(device, streamConfig: &streamConfig)))
        }
    }

    // Both the callback and its teardown run on the main run loop. The
    // callback only requests a refresh. IOKit reads run on the utility queue.
    @MainActor private static func registerPowerNotifications(
        _ refresh: @escaping @Sendable () -> Void) -> (@MainActor () -> Void) {
        let callback = Unmanaged.passRetained(PowerCallback(refresh))
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            if let context { Unmanaged<PowerCallback>.fromOpaque(context).takeUnretainedValue().refresh() }
        }, callback.toOpaque())?.takeRetainedValue() else {
            callback.release()
            return {}
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return {
            CFRunLoopSourceInvalidate(source)
            callback.release()
        }
    }

    private final class PowerCallback {
        let refresh: @Sendable () -> Void
        init(_ refresh: @escaping @Sendable () -> Void) { self.refresh = refresh }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func audioValue(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func audioDescription(_ device: AudioObjectID, streamConfig: inout AudioObjectPropertyAddress) -> String {
        guard device != kAudioObjectUnknown else { return "unavailable" }
        var property = address(kAudioDevicePropertyTransportType)
        let transport = switch audioValue(device, &property) {
        case kAudioDeviceTransportTypeBuiltIn: "built-in"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
        case kAudioDeviceTransportTypeHDMI: "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeVirtual: "virtual"
        case kAudioDeviceTransportTypeAggregate: "aggregate"
        default: "other"
        }
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &streamConfig, 0, nil, &bytes) == noErr,
            bytes >= MemoryLayout<AudioBufferList>.size, bytes <= 64 << 10 else { return transport }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &streamConfig, 0, nil, &bytes, storage) == noErr else { return transport }
        let buffers = storage.assumingMemoryBound(to: AudioBufferList.self)
        let count = Int(buffers.pointee.mNumberBuffers)
        guard bytes >= MemoryLayout<AudioBufferList>.size,
            count <= 1 + (Int(bytes) - MemoryLayout<AudioBufferList>.size) / MemoryLayout<AudioBuffer>.stride else { return transport }
        let channels = UnsafeMutableAudioBufferListPointer(buffers).reduce(0) { $0 + Int($1.mNumberChannels) }
        return "\(transport) \(channels) channels"
    }
}
