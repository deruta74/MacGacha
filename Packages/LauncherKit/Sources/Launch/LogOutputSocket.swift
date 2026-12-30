// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Dispatch
import Foundation
import LauncherCore

/// Both ends are nonblocking. A surviving child sees EPIPE without SIGPIPE when the launcher exits.
final class LogOutputSocket: Sendable {
    let output: ProcessOutput
    let input: Int32
    let queue: DispatchQueue
    let source: any DispatchSourceRead

    init?(label: String, qos: DispatchQoS, largeBuffers: Bool = false) {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        var enabled: Int32 = 1
        guard pair.allSatisfy({ fcntl($0, F_SETFD, FD_CLOEXEC) == 0 && fcntl($0, F_SETFL, O_NONBLOCK) == 0 }),
            setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { close(pair[0]); close(pair[1]); return nil }
        if largeBuffers {
            Self.enlarge(pair[1], option: SO_SNDBUF)
            Self.enlarge(pair[0], option: SO_RCVBUF)
        }
        let fd = pair[0]
        input = fd
        output = .session(ProcessOutputStream(handle: FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)))
        queue = DispatchQueue(label: label, qos: qos)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { close(fd) }
    }

    deinit { source.cancel() }

    private static func enlarge(_ descriptor: Int32, option: Int32) {
        for size in [2 << 20, 1 << 20, 512 << 10, 256 << 10, 128 << 10, 64 << 10] {
            var bytes = Int32(size)
            if setsockopt(descriptor, SOL_SOCKET, option, &bytes, socklen_t(MemoryLayout<Int32>.size)) == 0 { return }
        }
    }
}
