// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

/// Copy only the time and known diagnostic categories. CEF messages can
/// include full sign-in URLs, script text and game account information.
struct BrowserSignals {
    private var started: String?
    private var firstExit: (time: String, code: Int32?)?
    private typealias CommandFailure = (monthDay: String, time: String)
    private var lastCommandFailure: CommandFailure?
    private var exits = 0
    private var vulkan: String?
    private var egl: String?
    private var disabled: String?

    mutating func consume(_ line: String) {
        guard line.utf8.count <= 4096, line.contains(")] "),
            let header = line.firstMatch(of: /\[([0-9]{4})\/([0-9]{2})([0-9]{2})([0-9]{2}\.[0-9]{3}):(?:ERROR|INFO|WARNING):([A-Za-z_.]+)\([0-9]+\)\]\x20/) else { return }
        let time = "\(header.2):\(header.3):\(header.4)"
        let message = line[header.range.upperBound...]
        switch header.5 {
        case "API.cpp" where message.hasPrefix("zfb_init: Started browser"):
            if started == nil { started = time }
        case "gpu_process_host.cc" where message.hasPrefix("GPU process exited unexpectedly"):
            if firstExit == nil {
                let code = message.wholeMatch(of: /GPU process exited unexpectedly: exit_code=(-?[0-9]{1,10})\r?/)
                    .flatMap { Int32($0.1) }
                firstExit = (time, code)
            }
            exits += 1
        case "command_buffer_proxy_impl.cc" where message.hasPrefix("ContextResult::kTransientFailure: Failed to send GpuControl.CreateCommandBuffer."):
            lastCommandFailure = Self.latest(lastCommandFailure, (String(header.1), time))
        case "angle_platform_impl.cc", "gl_surface_egl.cc":
            if vulkan == nil, let match = message.firstMatch(of: /Internal Vulkan error \((-?[0-9]{1,10})\)/) {
                vulkan = "\(time) Vulkan error \(match.1)"
            }
            if egl == nil, message.contains("EGL_NOT_INITIALIZED") { egl = time }
        case "gpu_init.cc" where message.contains("GL is disabled"):
            if disabled == nil { disabled = time }
        default: break
        }
    }

    private static func latest(_ lhs: CommandFailure?, _ rhs: CommandFailure?) -> CommandFailure? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        // CEF includes MMDD but no year. Within one session January follows December.
        if lhs.monthDay.hasPrefix("12"), rhs.monthDay.hasPrefix("01") { return rhs }
        if rhs.monthDay.hasPrefix("12"), lhs.monthDay.hasPrefix("01") { return lhs }
        return (lhs.monthDay, lhs.time) < (rhs.monthDay, rhs.time) ? rhs : lhs
    }

    /// Chromium often mirrors the same events to both Unity and stderr.
    /// Use the more complete exit count, never sum duplicate transcripts.
    func observations(supplementedBy wine: Self) -> [String] {
        let started = started ?? wine.started
        let firstExit = wine.exits > exits ? wine.firstExit : firstExit
        let count = max(exits, wine.exits)
        let exit = firstExit.map { sample in
            let code = sample.code.map { value in
                // Wine maps both failed assertions and SIGABRT to 0x80000101.
                // Decode the number without inferring which component failed.
                let name = switch UInt32(bitPattern: value) {
                case 0x80000101: ", 0x80000101 EXCEPTION_WINE_ASSERTION"
                case 0xc0000005: ", 0xc0000005 STATUS_ACCESS_VIOLATION"
                default: ""
                }
                return " (exit code \(value)\(name))"
            } ?? ""
            return "\(sample.time) first unexpected exit\(code), GPU process exits: \(count)"
        }
        return [started.map { "\($0) browser started" }, exit,
            Self.latest(lastCommandFailure, wine.lastCommandFailure).map { "\($0.time) last GPU command buffer failure" },
            vulkan ?? wine.vulkan, (egl ?? wine.egl).map { "\($0) EGL_NOT_INITIALIZED" },
            (disabled ?? wine.disabled).map { "\($0) GL disabled" }].compactMap { $0 }
    }
}

struct SurroundSignals {
    private var route: String?
    private var focus: String?
    private var failed = false
    private var fallback = false

    mutating func consume(_ line: String) {
        guard line.utf8.count <= 512, let marker = line.range(of: "macgacha-surround: ") else { return }
        let message = line[marker.upperBound...].trimmingCharacters(in: .newlines)
        if message.hasPrefix("system renderer failed, rev2 output start=") {
            fallback = true
            if message != "system renderer failed, rev2 output start=0" { failed = true }
        } else if message.hasPrefix("stream output setup failed:") { failed = true }
        else if let m = message.wholeMatch(of: /stream output=([a-z-]{1,32}) device-channels=([0-9]{1,3}) channels=8 rate=([0-9]{1,6}) spatial=(.+)/) {
            // Wine 11.20 and the original 11.22 module append the failed step
            // and signed OSStatus. Validate the suffix without copying it.
            let mode: String
            switch m.4 {
            case "on", "off", "fallback": mode = String(m.4)
            case "off:device-channels": mode = "off"
            default:
                guard let detail = m.4.wholeMatch(of: /fallback:[a-z-]{1,32}:(-?[0-9]{1,10})/),
                    Int32(detail.1) != nil else { return }
                mode = "fallback"
            }
            switch m.1 {
            case "headphones", "built-in-speakers", "external-speakers", "not-queried", "stock", "stereo-downmix": break
            case "failed" where mode == "fallback": failed = true
            default: return
            }
            route = "last output: \(m.1), \(m.2) device channels, \(m.3) Hz, spatial \(mode)"
        } else if let m = message.wholeMatch(of: /focus=([01]) fullscreen=([01]) background-ms=([0-9]{1,4}) focused-ms=([0-9]{1,4})/) {
            focus = "last lead targets: focused \(m.4) ms, background \(m.3) ms (focus \(m.1), fullscreen \(m.2))"
        }
    }

    var observations: [String] {
        [route, focus, fallback ? "system renderer fallback to revision 2" : nil,
            failed ? "output setup failed" : nil].compactMap { $0 }
    }
}
