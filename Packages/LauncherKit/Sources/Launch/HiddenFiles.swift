// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore

public enum RestoreOutcome: Equatable, Sendable {
    case clean, conflict(movedTo: [URL]), pending(reason: String)
}

/// Synchronous I/O: async callers must use BlockingIO.run and hold session ownership.
public struct HiddenFiles: Sendable {
    private let fileOps: any FileOps
    private let hooks: LaunchFileHooks
    private let externalRecoveryNeeded: @Sendable (FileSystemIdentity, FileSystemIdentity) -> Bool
    private let keepsFileIdentity: @Sendable (URL) throws -> Bool
    public init() { self.init(fileOps: SystemFileOps(), hooks: .none) }
    package init(fileOps: any FileOps = SystemFileOps(), hooks: LaunchFileHooks = .none,
        externalRecoveryNeeded: @escaping @Sendable (FileSystemIdentity, FileSystemIdentity) -> Bool = { $0.volume != $1.volume },
        keepsFileIdentity: @escaping @Sendable (URL) throws -> Bool = VolumeCapabilities.keepsFileIdentityAcrossRenames(at:)) {
        self.fileOps = fileOps; self.hooks = hooks; self.externalRecoveryNeeded = externalRecoveryNeeded
        self.keepsFileIdentity = keepsFileIdentity
    }
    public func hide(_ paths: [SafeRelativePath], session: inout LaunchSession, journal: LaunchJournal) throws {
        try session.validate()
        guard session.state == .preparing, session.hides.isEmpty, paths.count <= 256,
            Set(paths.map(LaunchSession.pathKey)).count == paths.count,
            !paths.contains(where: { LaunchSession.pathKey($0).contains(".macgacha-hidden") }) else {
            throw LauncherError.io("Invalid hide request or unfinished session")
        }
        if let prior = try journal.read(game: session.game) {
            guard prior.sessionID == session.sessionID, prior.hides.isEmpty, prior.state == .preparing else {
                throw LauncherError.busy("Restore the unfinished launch before hiding files again")
            }
        }
        // The caller's snapshot stage ends only after this durable write. Errors
        // propagate unchanged so the launch manager can label that stage.
        hooks.reach(.beforeSnapshotWrite)
        try journal.write(session)
        hooks.reach(.afterSnapshotWrite)
        let fs = try installFileSystem(session).pinRoot()
        var prepared: [(entry: HideEntry, hidden: SafeRelativePath)] = []
        // Validate every selected target before moving any file.
        for path in paths {
            let name = path.components.last! + ".macgacha-hidden-" + session.sessionID.uuidString
            let hidden = try SafeRelativePath((Array(path.components.dropLast()) + [name]).joined(separator: "/"))
            guard try fs.itemType(at: hidden, allowingLeafSymlink: true) == nil else { throw LauncherError.io("Hide target already exists") }
            guard let fingerprint = try fingerprint(path, in: fs) else { continue } // Optional game file.
            prepared.append((HideEntry(path: path, hiddenName: name, size: fingerprint.size, sha256: fingerprint.sha256, status: .planned), hidden))
        }
        for item in prepared {
            session.hides.append(item.entry)
            hooks.reach(.beforePlannedWrite)
            try journal.write(session)
            hooks.reach(.afterPlannedWrite)
            hooks.reach(.beforeHideRename)
            try fs.moveRegularFile(at: item.entry.path, to: item.hidden, in: fs)
            hooks.reach(.afterHideRename)
            session.hides[session.hides.count - 1].status = .done
            hooks.reach(.beforeDoneWrite)
            try journal.write(session)
            hooks.reach(.afterDoneWrite)
        }
    }
    public func restore(session: inout LaunchSession, journal: LaunchJournal) throws -> RestoreOutcome {
        try restore(session: &session, journal: journal, retainResolvedJournal: false)
    }
    package func restore(session: inout LaunchSession, journal: LaunchJournal, retainResolvedJournal: Bool) throws -> RestoreOutcome {
        // Never turn caller-supplied or stale entries into ownership of files.
        guard let persisted = try journal.read(game: session.game), persisted.sessionID == session.sessionID else {
            return .pending(reason: "The launch journal is missing or belongs to another session")
        }
        session = persisted
        do {
            let fs = try installFileSystem(session).pinRoot()
            let appFS = try ContainedFileSystem(root: journal.paths.root, fileOps: fileOps).identifyingByContent(fs.identifiesByContent).pinRoot()
            session.state = .restoring
            hooks.reach(.beforeRestoreStateWrite)
            try journal.write(session)
            hooks.reach(.afterRestoreStateWrite)
            var note = try readNote(session, journal: journal)
            let recoveryFS = try prepareRecoveryLocation(session: &session, journal: journal, fs: fs, appFS: appFS, note: &note)
            while let entry = session.hides.first {
                try restoreEntry(entry, session: session, fs: fs, recoveryFS: recoveryFS, journal: journal, note: &note)
                session.hides.removeFirst()
                hooks.reach(.beforeResolvedWrite)
                try journal.write(session)
                hooks.reach(.afterResolvedWrite)
                // Only the durable resolved-entry write permits forgetting the
                // inode claim. A crash before it replays the claim and rehashes.
                note.intents?.removeAll { $0.entry.path == entry.path }
                try writeNote(note, session: session, journal: journal)
            }
            // Validate earlier recovery moves as well as entries still in the
            // journal: a crash can happen after the last resolved-entry write.
            for record in note.entries {
                let path = try recoveryPath(record.entry.path, session: session, journal: journal)
                guard try fingerprint(path, in: recoveryFS) == record.actual else {
                    throw LauncherError.io("A recovery copy is missing or changed")
                }
            }
            let conflicts = try note.entries.filter { $0.reason != .duplicate }.map {
                try recoveryPath($0.entry.path, session: session, journal: journal).resolved(against: recoveryBase(session, journal: journal))
            }
            session.state = conflicts.isEmpty ? .done : .recoveryConflict
            hooks.reach(.beforeFinalWrite)
            try journal.write(session)
            hooks.reach(.afterFinalWrite)
            // The resolved snapshot is durable before transient ownership state
            // is removed. Published recovery reports and copies are never removed.
            try removeState(session, journal: journal)
            if !retainResolvedJournal {
                hooks.reach(.beforeJournalDelete)
                try journal.delete(game: session.game)
                hooks.reach(.afterJournalDelete)
            }
            return conflicts.isEmpty ? .clean : .conflict(movedTo: conflicts)
        } catch let changed as ChangedSource {
            session.state = .recoveryConflict
            try? journal.write(session)
            try? publishPendingReport(session, journal: journal)
            return .conflict(movedTo: changed.locations)
        } catch {
            session.state = .recoveryPending
            // A failed metadata write never authorizes deletion. The previous
            // durable snapshot remains sufficient to retry all idempotent moves.
            try? journal.write(session)
            try? publishPendingReport(session, journal: journal)
            return .pending(reason: "Launch files could not be fully restored: \(error)")
        }
    }

    private func recoveryBase(_ session: LaunchSession, journal: LaunchJournal) -> URL {
        session.recoveryLocation?.root ?? journal.paths.root
    }

    private func prepareRecoveryLocation(session: inout LaunchSession, journal: LaunchJournal,
        fs: ContainedFileSystem, appFS: ContainedFileSystem, note: inout RecoveryNote) throws -> ContainedFileSystem {
        let parentURL = session.installRoot.deletingLastPathComponent()
        let relative = try SafeRelativePath(".macgacha-recovery/\(session.game)/\(session.sessionID.uuidString)")
        if let location = session.recoveryLocation {
            let parent = try ContainedFileSystem(root: parentURL, fileOps: fileOps, expectedRootIdentity: location.parentIdentity)
                .identifyingByContent(fs.identifiesByContent).pinRoot()
            try validateRecoveryDirectories(parent, relative: relative)
            guard let recovery = try parent.pinDirectoryIfPresent(at: relative), try recovery.rootIdentity() == location.identity else {
                throw LauncherError.io("Recovery directory was replaced")
            }
            return recovery
        }
        guard externalRecoveryNeeded(try fs.rootIdentity(), try appFS.rootIdentity()) else { return appFS }
        var needsArea = !note.entries.isEmpty || note.intents?.contains(where: { !$0.original }) == true
        for entry in session.hides where !needsArea {
            let hidden = try session.hiddenPath(entry)
            if let actual = try fingerprint(hidden, in: fs) {
                needsArea = try actual != Fingerprint(entry) || (fs.entryStamp(at: hidden)?.links != 1)
                    || (try fs.itemType(at: entry.path, allowingLeafSymlink: true) != nil)
            }
        }
        guard needsArea else { return appFS }
        // A legacy EXDEV attempt may already have an app-data intent, but no
        // publication. Migrate only after proving every such copy is still hidden.
        for record in note.entries {
            let destination = try recoveryPath(record.entry.path, session: session, journal: journal)
            guard try appFS.itemType(at: destination, allowingLeafSymlink: true) == nil,
                try fingerprint(session.hiddenPath(record.entry), in: fs) == record.actual else {
                throw LauncherError.io("Existing recovery ownership needs attention")
            }
        }
        for intent in note.intents ?? [] where !intent.original {
            guard intent.quarantine == nil,
                let stamp = try fs.entryStamp(at: session.hiddenPath(intent.entry)), intent.stamp.sameObject(as: stamp),
                try fingerprint(session.hiddenPath(intent.entry), in: fs) == intent.actual else {
                throw LauncherError.io("Existing recovery intent needs attention")
            }
        }
        let parent = try ContainedFileSystem(root: parentURL, fileOps: fileOps).identifyingByContent(fs.identifiesByContent).pinRoot()
        guard try parent.rootIdentity().volume == fs.rootIdentity().volume else {
            throw LauncherError.io("No recovery area outside the installation on its volume")
        }
        for count in 1...relative.components.count {
            let directory = try SafeRelativePath(relative.components.prefix(count).joined(separator: "/"))
            try parent.createDirectoryDurably(at: directory)
            try parent.requirePrivateDirectory(at: directory)
        }
        guard let recovery = try parent.pinDirectoryIfPresent(at: relative) else { throw LauncherError.io("Recovery directory is missing") }
        // Forget only failed cross-volume intents, while the durable hide list
        // still owns every source. Persist the new destination before any rename.
        note.entries.removeAll()
        note.intents?.removeAll { !$0.original }
        try writeNote(note, session: session, journal: journal)
        session.recoveryLocation = LaunchRecoveryLocation(root: relative.resolved(against: parentURL),
            parentIdentity: try parent.rootIdentity(), identity: try recovery.rootIdentity())
        try journal.write(session)
        return recovery
    }

    private func validateRecoveryDirectories(_ parent: ContainedFileSystem, relative: SafeRelativePath) throws {
        for count in 1...relative.components.count {
            try parent.requirePrivateDirectory(at: SafeRelativePath(relative.components.prefix(count).joined(separator: "/")))
        }
    }

    private func installFileSystem(_ session: LaunchSession) throws -> ContainedFileSystem {
        // SMB shares renumber a file on rename. There, the hide fingerprint (size and
        // SHA-256) plus mtime identifies a file instead of its inode. If the volume
        // cannot be inspected, keep inode identity: a mismatch stays pending.
        let byContent = (try? keepsFileIdentity(session.installRoot)) == false
        return try ContainedFileSystem(root: session.installRoot, fileOps: fileOps, expectedRootIdentity: session.installIdentity)
            .identifyingByContent(byContent)
    }

    private func restoreEntry(_ entry: HideEntry, session: LaunchSession, fs: ContainedFileSystem,
        recoveryFS: ContainedFileSystem, journal: LaunchJournal, note: inout RecoveryNote) throws {
        let hidden = try session.hiddenPath(entry)
        if let intent = note.intents?.first(where: { $0.entry.path == entry.path }) {
            try replay(intent, entry: entry, session: session, fs: fs, recoveryFS: recoveryFS, journal: journal, note: &note)
            // Replay resolves only a post-checked moved inode. If the source is
            // still in place, it clears the prepared intent and retries below.
            if note.intents?.contains(where: { $0.entry.path == entry.path }) == true { return }
        }
        let prior = note.entries.first { $0.entry.path == entry.path }
        if let prior, !sameEntry(prior.entry, entry) { throw LauncherError.journalCorrupt("Recovery entry does not match snapshot") }
        guard try fs.itemType(at: hidden, allowingLeafSymlink: true) != nil else {
            if let prior {
                let recovered = try recoveryPath(entry.path, session: session, journal: journal)
                guard try fingerprint(recovered, in: recoveryFS) == prior.actual else {
                    throw LauncherError.io("The recorded recovery move cannot be verified")
                }
                try fs.synchronizeAncestors(of: hidden)
                try recoveryFS.synchronizeAncestors(of: recovered)
            } else if entry.status == .done {
                guard try fingerprint(entry.path, in: fs) == Fingerprint(entry) else {
                    throw LauncherError.io("Both the hidden file and a verified restored original are missing")
                }
                try fs.synchronizeAncestors(of: entry.path)
            } else if try fs.itemType(at: entry.path, allowingLeafSymlink: true) != nil {
                try fs.synchronizeAncestors(of: entry.path)
            }
            return
        }
        try fs.withClaimedFile(at: hidden, permitHardLinks: true) { claim in
            let actual = Fingerprint(size: claim.stamp.size, sha256: claim.sha256)
            let hardLinked = claim.stamp.links != 1
            let direct = try !hardLinked && prior == nil && actual == Fingerprint(entry)
                && fs.itemType(at: entry.path, allowingLeafSymlink: true) == nil
            let destination = direct ? entry.path : try recoveryPath(entry.path, session: session, journal: journal)
            let targetFS = direct ? fs : recoveryFS
            guard try targetFS.itemType(at: destination, allowingLeafSymlink: true) == nil else {
                throw LauncherError.io("Recovery destination already exists")
            }
            if !direct && !hardLinked {
                if let prior {
                    guard prior.actual == actual else { throw LauncherError.io("Hidden copy changed during interrupted recovery") }
                } else {
                    let reason: RecoveryReason = actual != Fingerprint(entry) ? .invalidHidden
                        : (try fingerprint(entry.path, in: fs) == actual ? .duplicate : .differentOriginal)
                    note.entries.append(RecoveryRecord(entry: entry, actual: actual, reason: reason))
                }
            }
            let intent = MoveIntent(entry: entry, stamp: claim.stamp, actual: actual, original: direct, reviewRequired: hardLinked)
            note.intents = (note.intents ?? []) + [intent]
            hooks.reach(.beforeClaimWrite)
            if !direct { hooks.reach(.beforeRecoveryNoteWrite) }
            try writeNote(note, session: session, journal: journal)
            if !direct { hooks.reach(.afterRecoveryNoteWrite) }
            hooks.reach(.afterClaimWrite)
            hooks.reach(direct ? .beforeRestoreRename : .beforeRecoveryRename)
            let verified = try claim.move(to: destination, in: targetFS) {
                hooks.reach(.afterClaimRename)
            }
            hooks.reach(.afterClaimPostcheck)
            if !verified || hardLinked {
                try markChanged(intent, session: session, fs: fs, recoveryFS: recoveryFS, journal: journal, note: &note,
                    quarantine: !hardLinked)
            }
            hooks.reach(direct ? .afterRestoreRename : .afterRecoveryRename)
        }
    }

    private func replay(_ intent: MoveIntent, entry: HideEntry, session: LaunchSession, fs: ContainedFileSystem,
        recoveryFS: ContainedFileSystem, journal: LaunchJournal, note: inout RecoveryNote) throws {
        guard sameEntry(intent.entry, entry) else { throw LauncherError.journalCorrupt("Move intent does not match snapshot") }
        if intent.reviewRequired {
            if intent.quarantineRequired == true {
                try markChanged(intent, session: session, fs: fs, recoveryFS: recoveryFS, journal: journal, note: &note)
            }
            throw ChangedSource(locations: [try changedLocation(intent, session: session, recoveryFS: recoveryFS, journal: journal)])
        }
        let hidden = try session.hiddenPath(entry)
        if try fs.itemType(at: hidden, allowingLeafSymlink: true) != nil {
            try fs.withClaimedFile(at: hidden) { claim in
                guard claim.stamp.matches(intent.stamp), claim.sha256 == intent.actual.sha256 else {
                    throw LauncherError.io("Prepared move source changed")
                }
            }
            note.intents?.removeAll { $0.entry.path == entry.path }
            try writeNote(note, session: session, journal: journal)
            return
        }
        let destination = intent.original ? entry.path : try recoveryPath(entry.path, session: session, journal: journal)
        let targetFS = intent.original ? fs : recoveryFS
        guard try targetFS.itemType(at: destination, allowingLeafSymlink: true) != nil else { throw LauncherError.io("Claimed move is missing") }
        guard let current = try targetFS.entryStamp(at: destination), intent.stamp.sameObject(as: current) else {
            throw LauncherError.io("original replaced by another file")
        }
        let verified: Bool
        do {
            verified = try targetFS.withClaimedFile(at: destination) { claim in
                guard intent.stamp.sameContentMetadata(as: claim.stamp), claim.sha256 == intent.actual.sha256 else { return false }
                return try claim.verifiesPublication(at: destination, in: targetFS)
            }
        } catch LauncherError.cancelled { throw LauncherError.cancelled }
        catch {
            // A content-identity read failure proves nothing about ownership; retry later.
            if targetFS.identifiesByContent || intent.stamp.byContent == true { throw error }
            try markChanged(intent, session: session, fs: fs, recoveryFS: recoveryFS, journal: journal, note: &note); return
        }
        guard verified else {
            try markChanged(intent, session: session, fs: fs, recoveryFS: recoveryFS, journal: journal, note: &note)
            return
        }
        try fs.synchronizeAncestors(of: hidden)
        try targetFS.synchronizeAncestors(of: destination)
    }

    private func markChanged(_ intent: MoveIntent, session: LaunchSession, fs: ContainedFileSystem,
        recoveryFS: ContainedFileSystem, journal: LaunchJournal, note: inout RecoveryNote, quarantine: Bool = true) throws {
        guard let index = note.intents?.firstIndex(where: { $0.entry.path == intent.entry.path }) else { throw LauncherError.io("Move intent missing") }
        let destination = intent.original ? intent.entry.path : try recoveryPath(intent.entry.path, session: session, journal: journal)
        let sourceFS = intent.original ? fs : recoveryFS
        // Without stable inodes, matching metadata cannot prove that a file whose
        // content differs is ours. Leave it where it is and report it for review.
        guard quarantine, !sourceFS.identifiesByContent, intent.stamp.byContent != true else {
            note.intents?[index].reviewRequired = true
            note.intents?[index].quarantineRequired = false
            try writeNote(note, session: session, journal: journal)
            throw ChangedSource(locations: [try changedLocation(intent, session: session, recoveryFS: recoveryFS, journal: journal)])
        }
        let unverified = try SafeRelativePath(recoveryPath(intent.entry.path, session: session, journal: journal).description + ".unverified")
        var operation: QuarantineIntent
        if let existing = note.intents?[index].quarantine {
            operation = existing
        } else {
            guard let current = try sourceFS.entryStamp(at: destination), intent.stamp.sameObject(as: current) else {
                throw LauncherError.io("original replaced by another file")
            }
            operation = QuarantineIntent(expected: intent.stamp, destination: unverified, state: .prepared)
            note.intents?[index].reviewRequired = true
            note.intents?[index].quarantineRequired = true
            note.intents?[index].quarantine = operation
            // The claimed dev/ino and exact target are durable before the
            // quarantine syscall. A pathname alone never establishes ownership.
            try writeNote(note, session: session, journal: journal)
        }
        switch operation.state {
        case .returned:
            throw LauncherError.io("original replaced by another file")
        case .conflict, .quarantined:
            let expected = operation.state == .conflict ? operation.displaced : operation.expected
            guard let expected, let current = try recoveryFS.entryStamp(at: unverified), expected.sameObject(as: current) else {
                throw LauncherError.io("Recorded quarantine changed; manual recovery needed")
            }
            throw ChangedSource(locations: [unverified.resolved(against: recoveryBase(session, journal: journal))])
        case .returning:
            try returnDisplaced(operation, index: index, original: destination, sourceFS: sourceFS,
                recoveryFS: recoveryFS, session: session, journal: journal, note: &note)
        case .prepared:
            if let recovered = try recoveryFS.entryStamp(at: unverified) {
                // A crash may precede the post-rename evidence write. Only a
                // matching claimed inode is ours. Keep any other recovery entry
                // in place and record its location; never guess at a rollback.
                if operation.expected.sameObject(as: recovered) { operation.state = .quarantined }
                else { throw LauncherError.io("Quarantine destination identity is uncertain; manual recovery needed") }
                note.intents?[index].quarantine = operation
                try writeNote(note, session: session, journal: journal)
                throw ChangedSource(locations: [unverified.resolved(against: recoveryBase(session, journal: journal))])
            }
            hooks.reach(.beforeQuarantineRename)
            let moved = try sourceFS.quarantineEntry(at: destination, to: unverified, in: recoveryFS,
                matching: operation.expected, afterRename: { hooks.reach(.afterQuarantineRename) }) { actual in
                if operation.expected.sameObject(as: actual) { operation.state = .quarantined }
                else { operation.displaced = actual; operation.state = .returning }
                note.intents?[index].quarantine = operation
                try writeNote(note, session: session, journal: journal)
                hooks.reach(.afterQuarantineEvidence)
            }
            guard moved else { throw LauncherError.io("original replaced by another file") }
            if operation.state == .returning {
                try returnDisplaced(operation, index: index, original: destination, sourceFS: sourceFS,
                    recoveryFS: recoveryFS, session: session, journal: journal, note: &note)
            }
            throw ChangedSource(locations: [unverified.resolved(against: recoveryBase(session, journal: journal))])
        }
    }

    private func returnDisplaced(_ operation: QuarantineIntent, index: Int, original: SafeRelativePath,
        sourceFS: ContainedFileSystem, recoveryFS: ContainedFileSystem, session: LaunchSession,
        journal: LaunchJournal, note: inout RecoveryNote) throws {
        guard let displaced = operation.displaced else { throw LauncherError.journalCorrupt("Missing displaced identity") }
        var operation = operation
        if try recoveryFS.entryStamp(at: operation.destination) == nil {
            guard let current = try sourceFS.entryStamp(at: original), displaced.sameObject(as: current) else {
                throw LauncherError.io("Displaced file location is uncertain")
            }
            operation.state = .returned
            note.intents?[index].quarantine = operation
            try writeNote(note, session: session, journal: journal)
            throw LauncherError.io("original replaced by another file")
        }
        guard let current = try recoveryFS.entryStamp(at: operation.destination), displaced.sameObject(as: current) else {
            throw LauncherError.io("Displaced recovery file was replaced")
        }
        if try sourceFS.entryStamp(at: original) == nil {
            do {
                // The returning intent already durably contains this inode.
                hooks.reach(.beforeQuarantineReturn)
                let moved = try recoveryFS.quarantineEntry(at: operation.destination, to: original, in: sourceFS,
                    matching: displaced, afterRename: { hooks.reach(.afterQuarantineReturn) }) { actual in
                    operation.returned = actual
                    operation.state = .returned
                    note.intents?[index].quarantine = operation
                    try writeNote(note, session: session, journal: journal)
                }
                guard moved else { throw LauncherError.io("Displaced recovery file was replaced") }
            } catch {
                // A raced-in original wins. Only report the recovery location
                // if the displaced inode is still there; otherwise stay pending.
                guard let recovered = try recoveryFS.entryStamp(at: operation.destination), displaced.sameObject(as: recovered),
                    try sourceFS.entryStamp(at: original) != nil else { throw error }
                operation.state = .conflict
                note.intents?[index].quarantine = operation
                try writeNote(note, session: session, journal: journal)
                throw ChangedSource(locations: [operation.destination.resolved(against: recoveryBase(session, journal: journal))])
            }
            throw LauncherError.io("original replaced by another file")
        }
        operation.state = .conflict
        note.intents?[index].quarantine = operation
        try writeNote(note, session: session, journal: journal)
        throw ChangedSource(locations: [operation.destination.resolved(against: recoveryBase(session, journal: journal))])
    }

    private func changedLocation(_ intent: MoveIntent, session: LaunchSession, recoveryFS: ContainedFileSystem,
        journal: LaunchJournal) throws -> URL {
        let recovered = try recoveryPath(intent.entry.path, session: session, journal: journal)
        // An older build may already have moved the file into quarantine.
        let unverified = try SafeRelativePath(recovered.description + ".unverified")
        if intent.quarantine != nil, try recoveryFS.itemType(at: unverified, allowingLeafSymlink: true) != nil {
            return unverified.resolved(against: recoveryBase(session, journal: journal))
        }
        return intent.original ? intent.entry.path.resolved(against: session.installRoot)
            : recovered.resolved(against: recoveryBase(session, journal: journal))
    }

    private func writeNote(_ note: RecoveryNote, session: LaunchSession, journal: LaunchJournal) throws {
        // Direct restores need durable inode intents too, but those are internal
        // transaction state, not evidence of copies preserved for the user.
        try journal.withOwnership { metadata in
            try journal.writeMetadata(journal.encode(note), to: statePath(session, journal: journal), in: metadata)
            if !note.entries.isEmpty {
                try journal.writeMetadata(journal.encode(note), to: notePath(session, journal: journal), in: metadata)
            }
        }
    }

    private func removeState(_ session: LaunchSession, journal: LaunchJournal) throws {
        let path = try statePath(session, journal: journal)
        try journal.withOwnership { metadata in
            if try metadata.itemType(at: path) != nil { try metadata.removeFile(at: path) }
        }
    }

    private func publishPendingReport(_ session: LaunchSession, journal: LaunchJournal) throws {
        var note = try readNote(session, journal: journal)
        note.message = note.entries.isEmpty
            ? "Launch recovery is pending; some files still need attention. No verified recovery copies are recorded yet."
            : "Copies preserved during launch recovery; some files still need attention."
        try journal.withOwnership { metadata in
            try journal.writeMetadata(journal.encode(note), to: notePath(session, journal: journal), in: metadata)
        }
    }

    private func readNote(_ session: LaunchSession, journal: LaunchJournal) throws -> RecoveryNote {
        let state = try statePath(session, journal: journal)
        let stateData = try journal.readData(at: state)
        let source = try stateData == nil ? notePath(session, journal: journal) : state
        guard let data = try stateData ?? journal.readData(at: source) else { return RecoveryNote(sessionID: session.sessionID) }
        var note = try JSONDecoder().decode(RecoveryNote.self, from: data)
        guard note.sessionID == session.sessionID, note.entries.count <= 256,
            Set(note.entries.map { LaunchSession.pathKey($0.entry.path) }).count == note.entries.count else {
            throw LauncherError.journalCorrupt("Invalid recovery note")
        }
        for record in note.entries {
            guard record.actual.size >= 0, record.actual.sha256.algorithm == .sha256,
                record.entry.hiddenName == record.entry.path.components.last! + ".macgacha-hidden-" + session.sessionID.uuidString else {
                throw LauncherError.journalCorrupt("Invalid recovery note entry")
            }
        }
        let intents = note.intents ?? []
        guard intents.count <= 256, Set(intents.map { LaunchSession.pathKey($0.entry.path) }).count == intents.count else {
            throw LauncherError.journalCorrupt("Invalid move intents")
        }
        for intent in intents {
            guard intent.actual.size == intent.stamp.size, intent.actual.size >= 0,
                intent.actual.sha256.algorithm == .sha256, intent.stamp.links > 0,
                intent.entry.hiddenName == intent.entry.path.components.last! + ".macgacha-hidden-" + session.sessionID.uuidString,
                !LaunchSession.pathKey(intent.entry.path).contains(".macgacha-hidden") else {
                throw LauncherError.journalCorrupt("Invalid move intent")
            }
        }
        for intent in intents {
            if let operation = intent.quarantine {
                let target = try SafeRelativePath(recoveryPath(intent.entry.path, session: session, journal: journal).description + ".unverified")
                guard operation.expected.sameObject(as: intent.stamp), operation.destination == target,
                    (operation.state != .returning && operation.state != .conflict) || operation.displaced != nil else {
                    throw LauncherError.journalCorrupt("Invalid quarantine intent")
                }
            }
        }
        // A previous atomic note rename may have become visible before its
        // directory sync failed. Heal that barrier before relying on the note
        // as durable ownership evidence for any game-file move.
        try journal.withOwnership { metadata in
            try metadata.synchronizeAncestors(of: source)
        }
        // Legacy/published reports may predate the durable resolved-entry write.
        // The journal decides which intents are still needed for replay.
        note.intents?.removeAll { intent in !session.hides.contains { $0.path == intent.entry.path } }
        return note
    }
    private func statePath(_ session: LaunchSession, journal: LaunchJournal) throws -> SafeRelativePath {
        try journal.relative(session.game, "recovery/.\(session.sessionID.uuidString).state")
    }
    private func sameEntry(_ lhs: HideEntry, _ rhs: HideEntry) -> Bool {
        lhs.path == rhs.path && lhs.hiddenName == rhs.hiddenName && lhs.size == rhs.size && lhs.sha256 == rhs.sha256
    }
    private func recoveryPath(_ path: SafeRelativePath, session: LaunchSession, journal: LaunchJournal) throws -> SafeRelativePath {
        if session.recoveryLocation != nil { return path }
        return try journal.relative(session.game, "recovery/\(session.sessionID.uuidString)/\(path)")
    }
    private func notePath(_ session: LaunchSession, journal: LaunchJournal) throws -> SafeRelativePath {
        try journal.relative(session.game, "recovery/\(session.sessionID.uuidString).json")
    }
    private func fingerprint(_ path: SafeRelativePath, in fs: ContainedFileSystem) throws -> Fingerprint? {
        guard let size = try fs.size(at: path) else { return nil }
        return try fs.withClaimedFile(at: path) { claim in
            guard claim.stamp.size == size else { throw LauncherError.io("File changed while hashing") }
            return Fingerprint(size: size, sha256: claim.sha256)
        }
    }
}

private struct Fingerprint: Codable, Equatable {
    let size: Int64
    let sha256: Digest
    init(size: Int64, sha256: Digest) { self.size = size; self.sha256 = sha256 }
    init(_ entry: HideEntry) { size = entry.size; sha256 = entry.sha256 }
}
private enum RecoveryReason: String, Codable { case duplicate, differentOriginal, invalidHidden }
private struct RecoveryRecord: Codable {
    let entry: HideEntry
    let actual: Fingerprint
    let reason: RecoveryReason
}
private struct ChangedSource: Error {
    let locations: [URL]
}
private struct MoveIntent: Codable {
    let entry: HideEntry
    let stamp: ContainedFileSystem.ClaimStamp
    let actual: Fingerprint
    let original: Bool
    var reviewRequired: Bool
    var quarantineRequired: Bool?
    var quarantine: QuarantineIntent?
}
private struct QuarantineIntent: Codable {
    enum State: String, Codable { case prepared, quarantined, returning, returned, conflict }
    let expected: ContainedFileSystem.ClaimStamp
    let destination: SafeRelativePath
    var state: State
    var displaced: ContainedFileSystem.ClaimStamp?
    var returned: ContainedFileSystem.ClaimStamp?
}
private struct RecoveryNote: Codable {
    let sessionID: UUID
    var entries: [RecoveryRecord] = []
    var intents: [MoveIntent]?
    var message = "Copies preserved during launch recovery; changed or unverified files were never put over the current game files."
}

/// Explicit process-death seams only; no production environment switches.
package enum LaunchFileStep: String, Sendable {
    case beforeSnapshotWrite, afterSnapshotWrite, beforePlannedWrite, afterPlannedWrite
    case beforeHideRename, afterHideRename, beforeDoneWrite, afterDoneWrite
    case beforeRestoreStateWrite, afterRestoreStateWrite, beforeRestoreRename, afterRestoreRename
    case beforeRecoveryNoteWrite, afterRecoveryNoteWrite, beforeRecoveryRename, afterRecoveryRename
    case beforeClaimWrite, afterClaimWrite, afterClaimRename, afterClaimPostcheck
    case beforeQuarantineRename, afterQuarantineRename, afterQuarantineEvidence, beforeQuarantineReturn, afterQuarantineReturn
    case beforeResolvedWrite, afterResolvedWrite, beforeFinalWrite, afterFinalWrite, beforeJournalDelete, afterJournalDelete
    package static let hideSteps: [Self] = [.beforeSnapshotWrite, .afterSnapshotWrite, .beforePlannedWrite, .afterPlannedWrite,
        .beforeHideRename, .afterHideRename, .beforeDoneWrite, .afterDoneWrite]
    package static let restoreSteps: [Self] = [.beforeRestoreStateWrite, .afterRestoreStateWrite, .beforeRestoreRename, .afterRestoreRename,
        .beforeRecoveryNoteWrite, .afterRecoveryNoteWrite, .beforeRecoveryRename, .afterRecoveryRename,
        .beforeResolvedWrite, .afterResolvedWrite, .beforeFinalWrite, .afterFinalWrite, .beforeJournalDelete, .afterJournalDelete]
}

package struct LaunchFileHooks: Sendable {
    private let point: LaunchFileStep?
    private let action: (@Sendable () -> Void)?
    package static let none = LaunchFileHooks()
    private init() { point = nil; action = nil }
    package init(at point: LaunchFileStep, action: @escaping @Sendable () -> Void) { self.point = point; self.action = action }
    func reach(_ point: LaunchFileStep) { if self.point == point { action?() } }
}
