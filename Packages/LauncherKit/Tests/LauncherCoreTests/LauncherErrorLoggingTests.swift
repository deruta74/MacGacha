// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation
import Testing
@testable import LauncherCore

struct LauncherErrorLoggingTests {
    @Test(arguments: [ENOEXEC, EBADARCH, ENOENT])
    func foundationSpawnFailuresKeepOnlyTypedErrno(code: Int32) {
        let cause = NSError(domain: NSPOSIXErrorDomain, code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "/Users/private-person/wine token=planted-secret"])
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSExecutableLoadError,
            userInfo: [NSUnderlyingErrorKey: cause, NSFilePathErrorKey: "/Users/private-person/wine"])
        for error in [cause, wrapped] {
            #expect(LauncherError.processLaunchFailure(error) == .processSpawnFailed(errno: code))
        }
        let reason = LauncherError.processSpawnFailed(errno: code).logReason
        #expect(reason == (code == ENOEXEC ? "ENOEXEC" : code == EBADARCH ? "EBADARCH" : "ENOENT"))
    }

    @Test func cocoaArchitectureFailureKeepsSafeReason() {
        let error = NSError(domain: NSCocoaErrorDomain, code: NSExecutableArchitectureMismatchError,
            userInfo: [NSFilePathErrorKey: "/Users/private-person/wine"])
        #expect(LauncherError.processLaunchFailure(error) == .processSpawnFailed(errno: EBADARCH))
    }

    @Test func unknownErrnoIsNumericAndFreeFormMessagesAreNotReasons() {
        #expect(LauncherError.processSpawnFailed(errno: .max).logReason == "errno 2147483647")
        #expect(LauncherError.io("Spawning process: EBADARCH /Users/private-person token=planted-secret").logReason == nil)
        #expect(LauncherError.transport("planted-secret").logReason == nil)
    }

    @Test func journalReasonsKeepOnlyFixedPlainText() {
        #expect(LauncherError.journalCorrupt("Reopen journal after failed append").journalLogReason == "Reopen journal after failed append")
        #expect(LauncherError.journalCorrupt("commitStarted without batchStarted").journalLogReason == "commitStarted without batchStarted")
        #expect(LauncherError.journalCorrupt("Journal record exceeds 65536 bytes").journalLogReason == "Journal record exceeds 65536 bytes")
        #expect(LauncherError.journalCorrupt("Missing /Users/private-person/Games/plan.json").journalLogReason == nil)
        #expect(LauncherError.journalCorrupt("token=planted-secret").journalLogReason == nil)
        #expect(LauncherError.journalCorrupt("").journalLogReason == nil)
        #expect(LauncherError.journalCorrupt(String(repeating: "a", count: 81)).journalLogReason == nil)
        #expect(LauncherError.io("Reopen journal after failed append").journalLogReason == nil)
    }
}
