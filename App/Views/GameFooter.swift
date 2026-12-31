// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import DownloadEngine
import GameLibrary
import Launch
import LauncherCore
import SwiftUI

/// Sheets that act on one game, opened from its footer.
enum GameSheet: Identifiable, Hashable {
    case profileName(String, AccountProfile)
    case install(String), voices(String), settings(String), setup(String), rosetta(String), wishExport(String), launchDetails(String), recording(RecordingItem)

    var id: String {
        switch self {
        case .profileName(let game, let profile): "profile-name-\(game)-\(profile.rawValue)"
        case .install(let game): "install-\(game)"
        case .voices(let game): "voices-\(game)"
        case .settings(let game): "settings-\(game)"
        case .setup(let game): "setup-\(game)"
        case .rosetta(let game): "rosetta-\(game)"
        case .wishExport(let game): "wish-export-\(game)"
        case .launchDetails(let game): "launch-details-\(game)"
        case .recording(let item): "recording-\(item.name)"
        }
    }
}

/// Bottom of the launcher: the game's status, its menu and the one action that matters now.
struct GameFooter: View {
    @Environment(AppModel.self) private var model
    let game: LauncherGame
    let art: GameArt?
    let highlights: GameHighlights?
    let images: ArtImageCache
    @Binding var panel: Panel?
    @Binding var gameSheet: GameSheet?
    @Binding var animated: Bool
    /// The slide on screen has its own video, so there is something to switch to.
    var slideHasVideo = false
    @State private var confirmingParts = false
    @State private var confirmingUninstall = false
    @State private var confirmingPreDownloadDeletion = false
    @State private var confirmingSandboxRemoval = false
    @State private var progressHovered = false

    private var state: GameState { model.games[game.id] ?? GameState(status: .unknown) }
    private var launch: LaunchUIState? { model.launchState(for: game.id) }
    private var action: PrimaryAction { model.primaryGameAction(game.id) }

    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 16) {
                title
                if let highlights {
                    HighlightsButton(highlights: highlights, images: images)
                }
                EventsPanel(events: model.launcherEvents(for: game.id))
            }
            Spacer(minLength: 24)
            VStack(alignment: .trailing, spacing: 10) {
                if let note = otherRegionNote {
                    OtherRegionNote(text: note.text) { model.region = note.region }
                }
                if state.isAutomaticSandboxUpdate {
                    SandboxUpdateBar(game: game, state: state)
                        .transition(.opacity)
                }
                if showsPreDownload {
                    PreDownloadBar(game: game, gameIsLive: launch.map { if case .failed = $0 { false } else { true } } ?? false)
                }
                if installedVersion != nil || showsServerPicker {
                    HStack(spacing: 8) {
                        if installedVersion != nil, model.showsProfileMenu(game.id) {
                            WineProfileMenu(gameID: game.id, gameSheet: $gameSheet, compact: true)
                        }
                        if showsServerPicker {
                            HonkaiServerPicker()
                        }
                        if let installedVersion {
                            InfoCapsule(text: installedVersion, systemImage: nil)
                                .accessibilityLabel(Text("Version \(installedVersion)", comment: "A dependency's version or build number, e.g. Version 11.0-1"))
                        }
                        if installedVersion != nil, let playTime {
                            InfoCapsule(text: TimeText.duration(playTime.totalSeconds), systemImage: "clock")
                                .help(TimeText.lastSession(playTime))
                                .accessibilityLabel(Text(verbatim: TimeText.played(playTime.totalSeconds)))
                                .accessibilityHint(Text(verbatim: TimeText.lastSession(playTime)))
                        }
                    }
                }
                RecordingCapsule(gameID: game.id, isIdle: installedVersion != nil) { gameSheet = .recording($0) }
                let line = action == .progress && progressHovered ? state.progressDetail ?? statusLine : statusLine
                if !line.isEmpty || launchLogAvailable {
                    FooterStatusNotice(title: line, isFailure: isLaunchFailure, showsLog: launchLogAvailable,
                        showsDetails: (isLaunchFailure || model.hostsFileRedirects(for: game.id) != nil) && model.hasLaunchDetails(game.id),
                        openDetails: { gameSheet = .launchDetails(game.id) }) {
                        model.openLaunchLog(game.id)
                    }
                    .transition(.opacity)
                }
                UpdatePlayControl(game: game)
                if let held = state.spaceShortage?.heldByMacOS {
                    PurgeableSpaceHint(bytes: held)
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: 480, alignment: .trailing)
                }
                HStack(spacing: 10) {
                    if slideHasVideo {
                        backgroundToggle
                    }
                    if showsMenu {
                        GameMenu(game: game, state: state, gameSheet: $gameSheet, confirmingUninstall: $confirmingUninstall,
                            confirmingPreDownloadDeletion: $confirmingPreDownloadDeletion,
                            confirmingSandboxRemoval: $confirmingSandboxRemoval)
                    }
                    if showsPreDownload {
                        PreDownloadButton(game: game, gameIsLive: launch.map { if case .failed = $0 { false } else { true } } ?? false)
                    }
                    PrimaryActionButton(game: game, action: action, state: state, panel: $panel,
                        gameSheet: $gameSheet, confirmingParts: $confirmingParts, confirmingUninstall: $confirmingUninstall,
                        progressHovered: $progressHovered)
                        .snowCap()
                }
                // Every action fits this height, so switching states never moves the footer.
                .frame(height: 52)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.smooth(duration: 0.25), value: action)
        .confirmationDialog("Continue in parts?", isPresented: $confirmingParts) {
            Button("Continue in Parts") {
                // Another game may have started meanwhile; approving now would only fail as busy.
                guard !model.isGameOperationRunning else { return }
                model.approveBatches(game.id)
            }
        } message: {
            Text(partsMessage)
        }
        .confirmationDialog("Delete the pre-download?", isPresented: $confirmingPreDownloadDeletion) {
            Button("Delete Pre-download", role: .destructive) {
                Task { await model.deletePreDownload(game.id) }
            }
        } message: {
            Text("The update will download these files again when it's released.")
        }
        .confirmationDialog("Remove Miliastra Sandbox?", isPresented: $confirmingSandboxRemoval) {
            Button("Remove", role: .destructive) { model.removeSandbox(game.id) }
        } message: {
            Text("Editing and test-playing stages in Miliastra Wonderland won't work until you install it again.")
        }
        .confirmationDialog("Uninstall \(game.name)?", isPresented: $confirmingUninstall) {
            Button("Uninstall", role: .destructive) {
                Task { await model.uninstallGame(game.id) }
            }
        } message: {
            Text(uninstallMessage)
        }
    }

    /// Switches between the animated background and the static image.
    private var backgroundToggle: some View {
        Button {
            animated.toggle()
        } label: {
            Image(systemName: animated ? "photo" : "play.rectangle")
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentTransition(.symbolEffect(.replace))
        }
        .launcherGlassButton()
        .buttonBorderShape(.circle)
        .snowCap(round: true)
        .foregroundStyle(.white)
        .help(backgroundToggleLabel)
        .accessibilityLabel(backgroundToggleLabel)
    }

    // A ternary of two literals is a String, which SwiftUI shows verbatim, so each branch is a Text.
    private var backgroundToggleLabel: Text {
        animated ? Text("Show a still background") : Text("Show the animated background")
    }

    /// HoYoPlay's art already carries the game's logo and event title, so the name
    /// is drawn only over the fallback tint.
    @ViewBuilder private var title: some View {
        if art?.background == nil {
            Text(game.name)
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 6)
        }
    }

    /// The installed version, shown in a capsule beside an idle game only, never over progress or a launch.
    private var installedVersion: String? {
        // A failed launch leaves the game as installed as before, so its facts stay.
        if case .failed = launch {} else if launch != nil { return nil }
        guard state.activity == nil || state.isAutomaticSandboxUpdate else { return nil }
        switch state.status {
        case .installed(let tag), .updateAvailable(let tag, _): return tag
        default: return nil
        }
    }

    /// Honkai Impact 3rd has one card for five servers, as in HoYoPlay.
    private var showsServerPicker: Bool { HonkaiImpactServer(rawValue: game.id) != nil }

    private var playTime: PlayTimeSummary? {
        guard let summary = model.playTime(for: game.id), summary.totalSeconds >= 60 else { return nil }
        return summary
    }

    private var isLaunchFailure: Bool {
        if case .failed = launch { return true }
        return false
    }

    private var launchLogAvailable: Bool {
        if case .failed(let failure) = launch, failure.hasLog, model.canOpenLaunchLog(game.id) { return true }
        return false
    }

    /// The pre-download sits beside an installed game, never over another operation's progress.
    private var showsPreDownload: Bool {
        if case .working = state.activity { return false }
        if case .resolving = state.activity { return false }
        return switch state.status {
        case .installed, .updateAvailable, .paused: true
        default: false
        }
    }

    private var showsMenu: Bool {
        // A background sandbox update leaves Play in place, so the menu stays too; its actions check the operation slot.
        switch state.isAutomaticSandboxUpdate ? nil : state.activity {
        // Nothing in the menu can run while an operation is in flight.
        case .resolving, .working: return false
        // Waiting for approval is a pause: Show in Finder and Uninstall stay reachable.
        case .needsApproval: return true
        case nil: break
        }
        // A planned install is cancelled from the menu.
        if model.scheduledInstall(for: game.id)?.isRunning == false { return true }
        return switch state.status {
        case .installed, .updateAvailable, .paused: true
        default: false
        }
    }

    /// A planned install or a queued update that hasn't started yet says when and why it waits.
    private var queueLine: String? {
        guard state.activity == nil, let entry = model.updateQueue.entries.first(where: { $0.id == game.id }) else { return nil }
        if let failure = model.queueFailure(for: game.id) {
            if case .approvalRequired = failure { return String(localized: "Not enough free space to install in one go.") }
            return failure.userMessage
        }
        if let install = model.scheduledInstall(for: game.id) {
            return install.isRunning ? nil : install.title
        }
        if entry.paused { return String(localized: "Paused — retry when ready.") }
        return model.queueWaiting(for: game.id)?.userMessage
    }

    private var statusLine: String {
        // A held queue entry explains itself first: its button offers Retry or Remove, not the action below.
        if action.showsHeldQueueEntry, model.heldAfterCurrent(for: game.id) {
            if let failure = model.queueFailure(for: game.id) {
                if case .approvalRequired = failure { return String(localized: "Not enough free space to install in one go.") }
                return failure.userMessage
            }
            return String(localized: "Paused — retry when ready.")
        }
        if case .working(let phase, _, _, _, _) = state.activity, !state.isAutomaticSandboxUpdate {
            switch phase {
            case .committing, .deleting, .cleaningUp: return String(localized: "Finishing up — this can't be paused")
            default:
                // A cancelled move is not resumed: the game simply stays where it was.
                if model.gameMovePhase(for: game.id) != nil {
                    return String(localized: "Keep MacGacha open — if you cancel, the game stays where it is")
                }
                // The button already shows progress and Pause. Hovering it adds the details.
                return ""
            }
        }
        switch action {
        case .install, .update, .resume, .continueInParts, .finishUninstall:
            if !model.canOperateGameDuringPlay(game.id, isDownload: action.isDownload(pendingKind: model.gameRecord(game.id)?.pending?.kind)) {
                return String(localized: "Available after the game closes.")
            }
        default: break
        }
        if let launchLine { return launchLine }
        if !state.isAutomaticSandboxUpdate, state.activity == nil, let failure = model.sandboxFailure(for: game.id) {
            return String(localized: "Miliastra Sandbox didn't update: \(failure.userMessage)",
                comment: "Quiet footer note; the argument is the reason. The game itself is fine.")
        }
        if case .needsRosetta = action {
            return String(localized: "Rosetta 2 is needed to run Windows games on this Mac")
        }
        switch model.runtimeSetupProgress[game.id] {
        case .installing: return String(localized: "Getting \(game.name) ready to play", comment: "Status while runtime setup runs; the argument is the game's name")
        case .failed(let message): return String(localized: "Setup didn't finish: \(message)", comment: "Runtime setup failure; the argument is the reason")
        case nil: break
        }
        // Play gave way to Set Up for a game that worked yesterday, so the line says why.
        if case .setUpRuntimes = action, model.runtimeSetupIsUpdate(for: game.id) {
            return String(localized: "A dependency update needs you to accept Apple's license terms")
        }
        // A disabled button shows no tooltip on macOS, so the reason it waits goes here.
        if let busy = busyElsewhere { return busy }
        // The result of a manual check stays until the status changes for another reason.
        switch model.gameUpdateCheck[game.id] {
        case .checking: return String(localized: "Checking for updates…")
        case .upToDate:
            if case .installed = state.status {
                return String(localized: "Up to date", comment: "Game status after a manual update check")
            }
        case .failed(let error):
            return String(localized: "Couldn't check for updates: \(error.userMessage)", comment: "Manual game update check failed; the argument is the reason")
        case .updateAvailable, nil: break
        }
        if let queued = queueLine { return queued }
        switch state.status {
        case .unknown: return String(localized: "Checking for updates…")
        case .notInstalled: return String(localized: "Not installed")
        // The version capsule and the Play button already say it.
        case .installed: return ""
        case .updateAvailable(_, let to):
            return String(localized: "Version \(to) is available", comment: "Game status; the argument is the newer game version")
        case .paused:
            return state.spaceShortage == nil ? String(localized: "Paused") : String(localized: "Paused — Not enough free disk space")
        case .uninstallPaused: return String(localized: "Uninstall didn't finish")
        case .locationUnavailable:
            // The drive name comes from the saved path, so it is known while the drive is away.
            return model.gameLocationHint(for: game.id) ?? LaunchFailureInfo.locationUnavailableLine
        }
    }

    /// Something the last launch couldn't apply. It stays until Play is pressed again.
    private var note: String? {
        let hostsNote = model.hostsFileRedirects(for: game.id) == nil ? nil
            : String(localized: "/etc/hosts redirects this game's servers, so it may fail to connect",
                comment: "Footer note. /etc/hosts is a file path, keep it unchanged")
        // A note about this launch's own settings comes first. The hosts entries stay in Launch Details.
        return switch model.launchNotes[game.id] {
        case .starRailSettingsMissing:
            String(localized: "Change any option in the game's graphics settings once, then play again to use 120 FPS")
        case .surroundUnavailable:
            String(localized: "Surround sound wasn't available for this launch, so the game used stereo")
        case .surroundPreviewUnavailable:
            String(localized: "Surround 3 was unavailable. This launch used your usual surround sound.")
        case .fpsUnlockUnavailable:
            String(localized: "The frame-rate unlock didn't apply this time, so the game ran at its normal frame rate")
        case .frameLimitLeftToGame:
            // Informational, so a hosts-file warning wins. It follows the current display and settings,
            // so it disappears once the chosen display's refresh rate divides the limit.
            hostsNote ?? frameLimitNote
        case nil: hostsNote
        }
    }

    /// The frame-limit note for the display the game would use now, or nil when the limit divides its refresh rate.
    private var frameLimitNote: String? {
        guard let limit = model.launchSettings(for: game.id).frameLimit,
            !model.frameLimitDividesRefresh(for: game.id),
            let refresh = model.displayRefresh(for: game.id) else { return nil }
        let refreshHz = Int(refresh.rounded())
        return String(localized: "\(limit) FPS doesn't divide this display's \(refreshHz) Hz, so the game's own frame limit applied",
            comment: "Footer note. First argument is the frame limit, second the display refresh rate")
    }

    /// What the launch is doing, or why it stopped. Nil when the game isn't launching or running.
    private var launchLine: String? {
        switch launch {
        case .starting(let stage):
            switch stage {
            case .preflight, .lock, .snapshot: return String(localized: "Checking \(model.editionDisplayName(game))…", comment: "Launch status; the argument is the game's name")
            case .prepare: return String(localized: "Preparing Wine…")
            case .proxy, .spawn: return String(localized: "Starting \(model.editionDisplayName(game))…", comment: "Launch status; the argument is the game's name")
            case .watch: return String(localized: "Waiting for the game window…")
            case .restore, .report: return String(localized: "Restoring game files…")
            }
        case .running, .ready:
            if let note { return note }
            return String(localized: "Keep MacGacha open while you play — it restores the game's files when you quit")
        case .failed(let failure):
            return failure.footerLine(gameName: game.name, locationHint: model.gameLocationHint(for: game.id))
        case .recoveryNeeded(let reason): return reason
        case nil:
            if let note { return note }
            guard let other = playingElsewhere else { return nil }
            if case .recoveryNeeded = model.launchState(for: other.id) {
                return String(localized: "Waiting for \(model.editionDisplayName(other)) to put its files back", comment: "The argument is another game's name")
            }
            return String(localized: "\(model.editionDisplayName(other)) is running — quit it to play this one", comment: "The argument is another game's name")
        }
    }

    /// The status line already names the other region's game; this offers the way to it.
    private var otherRegionNote: (text: String, region: Region)? {
        guard let other = model.otherRegionActivity?.game else { return nil }
        let text = other.region == .mainlandChina
            ? String(localized: "Switch to Mainland China") : String(localized: "Switch to Global")
        return (text, other.region)
    }

    /// Only one game runs at a time, from pressing Play until its files are back.
    private var playingElsewhere: LauncherGame? {
        guard let owner = model.launchSlotOwner, owner != game.id else { return nil }
        return LauncherGame.all.first { $0.id == owner }
    }

    /// Set while another game holds the one operation slot and this game is idle.
    private var busyElsewhere: String? {
        if action == .play, model.canPlayAlongsideGameOperation(game.id) { return nil }
        guard model.isGameOperationRunning, state.activity == nil else { return nil }
        if model.afterCurrentPosition(for: game.id) != nil {
            return String(localized: "Starts by itself when the downloads ahead of it finish")
        }
        let other = LauncherGame.all.first { $0.id != game.id && model.games[$0.id]?.activity != nil }
        guard let other, case .working(let phase, _, _, _, _) = model.games[other.id]?.activity else {
            return String(localized: "Another game is busy — this one can start when it finishes")
        }
        if phase == .staging, model.canQueueAfterCurrent(game.id) {
            return String(localized: "\(model.editionDisplayName(other)) is downloading — this one can start right after it",
                comment: "The argument is another game's name; the button beside it queues this game")
        }
        return phase == .staging
            ? String(localized: "\(model.editionDisplayName(other)) is downloading — pause it to start this one", comment: "The argument is another game's name")
            : String(localized: "Waiting for \(model.editionDisplayName(other)) to finish", comment: "The argument is another game's name")
    }

    private var partsMessage: String {
        guard case .needsApproval(let required, let available) = state.activity else { return "" }
        return String(localized: """
            This needs \(ByteSize.text(required)) at once, but only \(ByteSize.text(available)) is free. \
            MacGacha can finish it in parts instead. \(game.name) can't be played until it's done.
            """, comment: "Sizes needed and free, then the game's name")
    }

    private var uninstallMessage: String {
        let record = model.gameRecord(game.id)
        var path = record?.installPath.path(percentEncoded: false) ?? String(localized: "its folder", comment: "Stands in for a folder path")
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let removal = record?.ownership == .adopted
            ? String(localized: "MacGacha removes the game files it manages from \(path). Other files in that folder are kept.",
                comment: "The argument is the game's folder")
            : String(localized: "The folder \(path) and everything in it will be removed.", comment: "The argument is the game's folder")
        switch state.status {
        case .paused:
            return String(localized: "The paused operation is discarded. \(removal)", comment: "The argument is the sentence about what is removed")
        case .uninstallPaused:
            return String(localized: "This finishes the uninstall that was interrupted. \(removal)",
                comment: "The argument is the sentence about what is removed")
        default: return removal
        }
    }
}

// MARK: - Primary action

/// The footer's big button. `PrimaryAction` decides what it is; this decides how it looks.
struct PrimaryActionButton: View {
    @Environment(\.newYear) private var newYear
    @Environment(AppModel.self) private var model
    let game: LauncherGame
    let action: PrimaryAction
    let state: GameState
    @Binding var panel: Panel?
    @Binding var gameSheet: GameSheet?
    @Binding var confirmingParts: Bool
    /// Space approval for a queued After Current job keeps it in the queue, unlike the manual Continue in Parts.
    @State private var confirmingQueuedParts = false
    @State private var submittingUpdate = false
    @Binding var confirmingUninstall: Bool
    @Binding var progressHovered: Bool

    /// Another game's operation holds the one slot; starting this one would only fail as busy.
    /// (This game's own running operation shows progress instead of a prominent button.)
    private var blockedDuringPlay: Bool {
        !model.canOperateGameDuringPlay(game.id, isDownload: action.isDownload(pendingKind: model.gameRecord(game.id)?.pending?.kind))
    }
    private var blocked: Bool { model.isGameOperationRunning || blockedDuringPlay }

    /// Another game holds the one launch slot, from pressing Play until its files are back.
    private var playingElsewhere: Bool {
        model.launchSlotOwner.map { $0 != game.id } ?? false
    }

    var body: some View {
        if action.showsHeldQueueEntry, let position = model.afterCurrentPosition(for: game.id) {
            queued(position)
        } else if action.showsHeldQueueEntry, model.heldAfterCurrent(for: game.id) {
            held
        } else {
            actionButton
        }
    }

    @ViewBuilder private var actionButton: some View {
        switch action {
        case .progress:
            progress
        case .preparing:
            waiting("Preparing…", spinner: true)
        case .install:
            if model.canQueueAfterCurrent(game.id) {
                prominent("Install After Current", alwaysEnabled: true) { gameSheet = .install(game.id) }
            } else {
                prominent("Install") { gameSheet = .install(game.id) }
            }
        case .resume:
            prominent("Resume") { model.resumeGame(game.id) }
        case .continueInParts:
            prominent("Continue in Parts…") { confirmingParts = true }
        case .finishUninstall:
            prominent("Finish Uninstall") { confirmingUninstall = true }
        case .update(let tag):
            if model.canQueueAfterCurrent(game.id) {
                prominent("Update After Current", alwaysEnabled: true) {
                    submittingUpdate = true
                    Task {
                        defer { submittingUpdate = false }
                        do { try await model.queueUpdateAfterCurrent(game.id) } catch { model.show(error) }
                    }
                }
                .disabled(submittingUpdate)
            } else {
                prominent("Update to \(tag)") { model.updateGame(game.id) }
            }
        case .setUpRuntimes:
            // Runtime downloads don't compete with a game download.
            if case .installing(let item, let step, let total, let fraction) = model.runtimeSetupProgress[game.id] {
                setupProgress(item: item, step: step, total: total, fraction: fraction)
            } else {
                prominent("Set Up…", alwaysEnabled: true) {
                    model.dismissRuntimeSetupFailure(for: game.id)
                    gameSheet = .setup(game.id)
                }
            }
        case .needsRosetta:
            prominent("Install Rosetta…", alwaysEnabled: true) { gameSheet = .rosetta(game.id) }
        case .locationUnavailable:
            waiting("Location Unavailable")
                .help(unavailablePath)
        case .play:
            prominent("Play", alwaysEnabled: true) { model.play(game.id) }
                .disabled(playingElsewhere || !model.canPlayAlongsideGameOperation(game.id))
        case .launching:
            launching
        case .playing:
            waiting("Playing", symbol: "gamecontroller.fill")
        case .recoveryNeeded:
            waiting("Restoring Files…", spinner: true)
        }
    }

    /// The circle buttons beside it use a 44-point label at the regular control size; matching both
    /// gives every footer control one height.
    private let labelHeight: CGFloat = 44

    private func prominent(_ title: LocalizedStringKey, alwaysEnabled: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            // Game tints are light, so the label takes the game's dark tone for contrast.
            Text(title)
                .frame(minWidth: 180, minHeight: labelHeight)
                .foregroundStyle(newYear ? Color(red: 0.03, green: 0.17, blue: 0.32) : game.deepTint)
        }
        .launcherGlassButton(prominent: true)
        .buttonBorderShape(.capsule)
        .tint(newYear ? Color(red: 0.68, green: 0.88, blue: 1) : game.tint)
        .font(.title3)
        .keyboardShortcut(.defaultAction)
        .disabled(blocked && !alwaysEnabled)
        .help(blocked && !alwaysEnabled
            ? (blockedDuringPlay ? Text("Available after the game closes.") : Text("Wait for the other game's download to finish or pause it"))
            : Text(verbatim: ""))
    }

    /// An After Current entry that couldn't start; the status line above says why.
    private var held: some View {
        Menu {
            if case .approvalRequired = model.queueFailure(for: game.id) {
                Button("Continue in Parts…", systemImage: "square.stack") { confirmingQueuedParts = true }
            } else {
                Button("Retry", systemImage: "arrow.clockwise") { model.retryQueuedUpdate(game.id) }
            }
            Button("Remove from queue", systemImage: "minus.circle") { model.removeQueuedUpdate(game.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                Text("Held in Queue", comment: "Footer button of a queued game that couldn't start; its menu offers Retry and Remove.")
            }
            .frame(minWidth: 180, minHeight: labelHeight)
        }
        .menuStyle(.button)
        .launcherGlassButton()
        .buttonBorderShape(.capsule)
        .font(.title3)
        .confirmationDialog("Continue in parts?", isPresented: $confirmingQueuedParts) {
            // Stays queued: it runs when its turn comes, also if another game is busy or the Mac is offline now.
            Button("Continue in Parts") { model.approveQueuedAfterCurrentSpace(game.id) }
        } message: {
            Text("Not enough free space to install in one go.")
        }
    }

    /// Waiting for the running download: its place in line, and a way out of the queue.
    private func queued(_ position: Int) -> some View {
        Menu {
            Button("Remove from queue", systemImage: "minus.circle") { model.removeQueuedUpdate(game.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "clock").accessibilityHidden(true)
                Text("Queued · #\(position)", comment: "Footer button of a game waiting for the current download; the number is its place in line.")
            }
            .frame(minWidth: 180, minHeight: labelHeight)
        }
        .menuStyle(.button)
        .launcherGlassButton()
        .buttonBorderShape(.capsule)
        .font(.title3)
    }

    private func waiting(_ title: LocalizedStringKey, spinner: Bool = false, symbol: String? = nil) -> some View {
        Button {} label: {
            HStack(spacing: 8) {
                if spinner { ProgressView().controlSize(.small) }
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
            .frame(minWidth: 180, minHeight: labelHeight)
        }
        .launcherGlassButton()
        .buttonBorderShape(.capsule)
        .font(.title3)
        .disabled(true)
    }

    private var progress: some View {
        HStack(spacing: 12) {
            // Ticks every second so the elapsed timer and the "longer than usual"
            // note appear even when no progress event arrives.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let label = progressLabel(at: .now)
                VStack(alignment: .leading, spacing: 6) {
                    Text(label)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        // The capsule grows with the label instead of truncating it.
                        .fixedSize(horizontal: true, vertical: false)
                    if let fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .tint(newYear ? NewYearTheme.progress : game.tint)
                .frame(minWidth: canPause ? 300 : Self.buttonlessWidth, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .ignore)
                // The size and speed only show on hover, so VoiceOver reads them here.
                .accessibilityLabel(state.progressDetail.map { StatusText.joined(label, $0) } ?? label)
            }
            if canPause {
                // Stopping a move cancels it rather than pausing, so the button says so.
                let moving = model.gameMovePhase(for: game.id) != nil
                Button {
                    model.pauseGame(game.id)
                } label: {
                    Image(systemName: moving ? "xmark" : "pause.fill")
                        .frame(width: 30, height: 30)
                }
                .launcherGlassButton()
                .buttonBorderShape(.circle)
                .help(moving ? "Cancel Move" : "Pause")
                .accessibilityLabel(moving ? "Cancel Move" : "Pause")
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, canPause ? 8 : 18)
        .frame(height: 52)
        .foregroundStyle(.white)
        .launcherGlass(in: .capsule)
        .onHover { progressHovered = $0 }
        .onDisappear { progressHovered = false }
    }

    /// The recommended runtimes install one after another; the label says which one and how far along the list.
    private func setupProgress(item: String, step: Int, total: Int, fraction: Double?) -> some View {
        let label = total > 1
            ? String(localized: "Installing \(item) (\(step) of \(total))…", comment: "Runtime setup progress; component name, its position, the number of components")
            : String(localized: "Installing \(item)…", comment: "Runtime setup progress; the argument is the component name")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(label)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .tint(newYear ? NewYearTheme.progress : game.tint)
            .frame(minWidth: 300, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            Button {
                model.cancelRuntimeSetup(for: game.id)
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 30, height: 30)
            }
            .launcherGlassButton()
            .buttonBorderShape(.circle)
            .help("Stop Setup")
            .accessibilityLabel("Stop Setup")
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .frame(height: 52)
        .foregroundStyle(.white)
        .launcherGlass(in: .capsule)
    }

    /// Starting has no meaningful fraction, so the bar runs indeterminate in the progress capsule's place.
    private var launching: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Starting…")
                .font(.callout.weight(.medium))
            ProgressView().progressViewStyle(.linear)
        }
        .tint(newYear ? NewYearTheme.progress : game.tint)
        .frame(width: Self.buttonlessWidth, alignment: .leading)
        .padding(.horizontal, 18)
        .frame(height: 52)
        .foregroundStyle(.white)
        .launcherGlass(in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Starting…")
    }

    /// Without a pause or stop button the bar takes that room, so every progress capsule is one width.
    private static let buttonlessWidth: CGFloat = 340

    private var phase: OperationPhase? {
        if case .working(let phase, _, _, _, _) = state.activity { return phase }
        return nil
    }

    /// Replacing files, deleting and final cleanup always run to the end, as for runtimes.
    private var canPause: Bool {
        switch phase {
        case .committing, .deleting, .cleaningUp: false
        default: true
        }
    }

    private var fraction: Double? {
        if case .working(_, let fraction, _, _, _) = state.activity { return fraction }
        return nil
    }

    private func progressLabel(at now: ContinuousClock.Instant) -> String {
        guard case .working(let phase, let fraction, _, let downloaded, _) = state.activity else { return "" }
        let localWork = (phase == .staging && downloaded == nil) || (phase == .checkingSpace && fraction != nil)
        let label = if let move = model.gameMovePhase(for: game.id) { move.label }
            else if let sandbox = model.sandboxPhaseLabel(for: game.id) { sandbox }
            else if localWork { String(localized: "Installing…") }
            else { RuntimePhaseText.label(for: phase, fraction: fraction) }
        switch state.timing?.display(at: now) ?? .none {
        case .none:
            return label
        case .remaining(let remaining):
            return StatusText.joined(label, TimeText.remaining(remaining))
        case .elapsed(let elapsed):
            return StatusText.joined(label, TimeText.elapsed(elapsed))
        case .slow(let elapsed):
            let slow = String(localized: "Taking longer than usual",
                comment: "Shown when an operation has made no progress for a while")
            guard let elapsed else { return StatusText.joined(label, slow) }
            return StatusText.joined(StatusText.joined(label, TimeText.elapsed(elapsed)), slow)
        }
    }

    private var unavailablePath: String {
        if case .locationUnavailable(let url) = state.status { return url.path(percentEncoded: false) }
        return ""
    }
}

// MARK: - Menu

/// Secondary actions for an installed or paused game.
struct GameMenu: View {
    @Environment(AppModel.self) private var model
    let game: LauncherGame
    let state: GameState
    @Binding var gameSheet: GameSheet?
    @Binding var confirmingUninstall: Bool
    @Binding var confirmingPreDownloadDeletion: Bool
    @Binding var confirmingSandboxRemoval: Bool
    @State private var choosingMoveFolder = false

    /// While waiting for approval only folder actions make sense; verify and voices would start new work.
    private var waitingForApproval: Bool {
        if case .needsApproval = state.activity { return true }
        return false
    }

    var body: some View {
        Menu {
            Section {
                if case .recoveryNeeded = model.launchState(for: game.id) {
                    Button("Try Restoring Again", systemImage: "arrow.clockwise") { model.retryRecovery(game.id) }
                }
                if model.scheduledInstall(for: game.id)?.isRunning == false {
                    Button("Cancel Scheduled Install", systemImage: "calendar.badge.minus") { model.cancelScheduledInstall(game.id) }
                }
                if isInstalled {
                    WineProfileMenu(gameID: game.id, gameSheet: $gameSheet, compact: false)
                    Button("Game Settings…", systemImage: "slider.horizontal.3") { gameSheet = .settings(game.id) }
                    if model.hasLaunchDetails(game.id) {
                        Button("Launch Details…", systemImage: "clock.arrow.circlepath") { gameSheet = .launchDetails(game.id) }
                    }
                }
            }
            if offersMaintenance {
                Section {
                    Button("Check for Updates", systemImage: "arrow.triangle.2.circlepath") { model.checkForGameUpdate(game.id) }
                        .disabled(model.gameUpdateCheck[game.id] == .checking)
                    Button("Verify Files", systemImage: "checkmark.shield") { model.verifyGame(game.id) }
                        .disabled(!model.canOperateGameDuringPlay(game.id, isDownload: false))
                }
            }
            Section {
                // Hidden while the drive is away: Finder can't reveal an unmounted folder.
                if let folder = model.gameLocationURL(for: game.id) {
                    Button("Show in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }
                // Read-only, so it stays available while the game runs or another game downloads.
                if isInstalled, model.offersScreenshots(for: game.id) {
                    // Looked up when the menu opens: the game creates the folder with the first screenshot.
                    let folder = model.screenshotsURL(for: game.id)
                    Button(model.screenshotsMenuTitle, systemImage: "photo.on.rectangle") {
                        if let folder { NSWorkspace.shared.open(folder) }
                    }
                    .disabled(folder == nil)
                    .help(folder == nil ? model.screenshotsHelp : "")
                }
                if isInstalled {
                    Button("Show Session Logs", systemImage: "doc.text.magnifyingglass") { model.showSessionLogs(for: game.id) }
                }
                if let target = model.recordingMarkerTarget(game.id) {
                    Button(model.recordingMarkerTitle, systemImage: "bookmark") {
                        Task { await model.markRecording(target) }
                    }
                }
                if model.canCaptureFreeze(game.id) {
                    Button("Capture a Freeze", systemImage: "snowflake") { model.startFreezeCapture(game.id) }
                }
                if model.canShowRecording(game.id) {
                    Button("Show Recording", systemImage: "record.circle") { model.showRecording(for: game.id) }
                }
                if let recording = model.savableRecording(for: game.id) {
                    Button("Save Recording…", systemImage: "square.and.arrow.down") { gameSheet = .recording(recording) }
                }
            }
            // Less frequent actions stay one level down, so the menu itself stays short.
            if isInstalled {
                Section {
                    Menu("More", systemImage: "ellipsis.circle") { moreItems }
                }
            }
            Section {
                if model.preDownloadState(for: game.id).canDelete {
                    Button("Delete Pre-download…", systemImage: "xmark.bin") { confirmingPreDownloadDeletion = true }
                    .disabled(model.isGameOperationRunning || isLive || !model.canOperateGameDuringPlay(game.id, isDownload: false))
                }
                Button("Uninstall…", systemImage: "trash", role: .destructive) { confirmingUninstall = true }
                    .disabled(model.isGameOperationRunning || isLive || !model.canOperateGameDuringPlay(game.id, isDownload: false))
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3)
                .frame(width: 44, height: 44)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .launcherGlassButton()
        .buttonBorderShape(.circle)
        .snowCap(round: true)
        .foregroundStyle(.white)
        .help("More for \(game.name)")
        .accessibilityLabel("More for \(game.name)")
        // The game goes into a folder with its usual name inside the chosen one.
        .fileImporter(isPresented: $choosingMoveFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            model.moveGame(game.id, to: folder)
        }
        .fileDialogMessage("Choose where to move \(game.name)")
        .fileDialogConfirmationLabel("Move Here")
    }

    /// Genshin's level editor. HoYoPlay installs it for everyone; here it is opt-in and then kept current.
    /// Checking and repairing files belong to an idle, installed game.
    private var offersMaintenance: Bool {
        isInstalled && !waitingForApproval && !model.isGameOperationRunning && !isLive
    }

    @ViewBuilder private var moreItems: some View {
        if offersMaintenance {
            if GameDefinition.find(game.id)?.voices.isEmpty == false {
                Button("Voice Packs…", systemImage: "waveform") { gameSheet = .voices(game.id) }
                    .disabled(!model.canOperateGameDuringPlay(game.id, isDownload: false))
            }
            sandboxItems
            if model.offersWishHistory(game.id) {
                Button("Export Wish History…", systemImage: "square.and.arrow.up") { gameSheet = .wishExport(game.id) }
                    .disabled(!model.canExportWishHistory(game.id))
            }
        }
        // An active pre-download of this game doesn't hide Move: the model pauses and drains it first.
        if !waitingForApproval, !isLive {
            Button("Move…", systemImage: "folder.badge.gearshape") { choosingMoveFolder = true }
                .disabled(!model.canMoveGame(game.id))
        }
        if model.canCreateShortcut(game.id) {
            Button("Create Shortcut", systemImage: "plus.app") {
                Task {
                    do {
                        let app = try await model.createShortcut(game.id)
                        // Selected in Finder, ready to drag to the Dock.
                        NSWorkspace.shared.activateFileViewerSelecting([app])
                    } catch { model.show(error) }
                }
            }
            .help("Adds \(game.name) to Applications. It starts the game without opening the launcher, and you can keep it in the Dock.")
        }
        if model.updateQueue.entries.contains(where: { $0.id == game.id }) {
            Button("Remove from queue", systemImage: "minus.circle") { model.removeQueuedUpdate(game.id) }
        } else if case .updateAvailable = state.status {
            // For a scheduled download; with another game busy, the footer offers Update After Current instead.
            Button("Queue Update", systemImage: "text.badge.plus") { model.enqueueUpdate(game.id) }
                .disabled(model.gameRecord(game.id)?.pending != nil || model.gameOperation?.id == game.id)
        }
    }

    @ViewBuilder private var sandboxItems: some View {
        switch model.sandboxState(for: game.id) {
        case .notInstalled(let size):
            Button("Install Miliastra Sandbox (\(ByteSize.text(size)))", systemImage: "square.stack.3d.up") {
                model.installSandbox(game.id)
            }
            .disabled(!model.canInstallSandbox(game.id))
            .help("The Miliastra Wonderland editor. The game opens it when you edit a stage or test-play it.")
        case .outdated:
            Button("Update Miliastra Sandbox", systemImage: "square.stack.3d.up") { model.updateSandbox(game.id) }
                .disabled(!model.canUpdateSandbox(game.id))
            removeSandboxItem
        case .installed:
            removeSandboxItem
        case nil:
            EmptyView()
        }
    }

    private var removeSandboxItem: some View {
        Button("Remove Miliastra Sandbox…", systemImage: "square.stack.3d.up.slash") { confirmingSandboxRemoval = true }
            .disabled(!model.canRemoveSandbox(game.id))
    }

    /// The game is launching, running or still being restored; its files must stay put.
    private var isLive: Bool {
        switch model.launchState(for: game.id) {
        case .starting, .running, .ready, .recoveryNeeded: true
        case .failed, nil: false
        }
    }

    private var isInstalled: Bool {
        switch state.status {
        case .installed, .updateAvailable: true
        default: false
        }
    }
}

/// Status lines built from parts read as one localized phrase each, never as fragments.
enum StatusText {
    static func joined(_ first: String, _ second: String) -> String {
        String(localized: "\(first) · \(second)", comment: "Joins two parts of a status line")
    }
}

extension GameState {
    /// Downloaded size and speed, shown while the pointer is over the progress capsule.
    var progressDetail: String? {
        guard case .working(.staging, _, let speed, let downloaded, let total) = activity else { return nil }
        var detail: String?
        if let downloaded, let total, total > 0 {
            detail = String(localized: "\(ByteSize.number(downloaded, unitOf: total)) of \(ByteSize.text(total))",
                comment: "Downloaded so far of the total, e.g. 18.3 of 136.5 GB")
        }
        if let speed, speed > 0 {
            let rate = String(localized: "\(ByteSize.text(speed))/s", comment: "Download speed, e.g. 47 MB/s")
            detail = detail.map { StatusText.joined($0, rate) } ?? rate
        }
        return detail
    }
}

/// Progress times, coarse on purpose: a smoothed estimate still wobbles by seconds.
enum TimeText {
    static func remaining(_ duration: Duration) -> String {
        let seconds = max(0, duration.components.seconds)
        guard seconds >= 60 else {
            return String(localized: "Less than a minute left", comment: "Estimated time remaining under one minute")
        }
        // Round up so the estimate never reaches "0 min" before the work ends.
        let minutes = Duration.seconds((seconds + 59) / 60 * 60)
        let text = minutes.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return String(localized: "\(text) left", comment: "Estimated time remaining, e.g. 12 min left")
    }

    /// Total play time: hours and minutes under ten hours, whole hours after that.
    static func duration(_ seconds: Double) -> String {
        let minutes = Int64(max(0, seconds) / 60)
        let units: Set<Duration.UnitsFormatStyle.Unit> = minutes >= 600 ? [.hours] : [.hours, .minutes]
        return Duration.seconds(minutes * 60)
            .formatted(.units(allowed: units, width: .abbreviated, maximumUnitCount: 2, fractionalPart: .hide(rounded: .down)))
    }

    static func played(_ seconds: Double) -> String {
        String(localized: "Played \(duration(seconds))", comment: "Total play time, e.g. Played 42 hr")
    }

    /// The last session for the game menu, e.g. "Last played yesterday for 1 hr 20 min".
    static func lastSession(_ summary: PlayTimeSummary) -> String {
        let when = summary.lastPlayed.formatted(.relative(presentation: .named))
        let length = Duration.seconds(Int64(max(60, summary.lastSessionSeconds) / 60) * 60)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return String(localized: "Last played \(when) for \(length)", comment: "Game menu; arguments are a relative date (yesterday) and a duration (1 hr 20 min)")
    }

    /// A running clock, e.g. 1:05, so a phase without a percentage visibly moves.
    static func elapsed(_ duration: Duration) -> String {
        duration.formatted(.time(pattern: duration >= .seconds(3600) ? .hourMinuteSecond : .minuteSecond))
    }
}

/// File sizes as people read them: decimal units, like Finder.
enum ByteSize {
    static func text(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    /// The number part of `bytes` in the unit `reference` is shown in, so "18.3 of 136.5 GB"
    /// doesn't repeat the unit.
    static func number(_ bytes: Int64, unitOf reference: Int64) -> String {
        let units: [(Int64, String)] = [(1_000_000_000_000, "TB"), (1_000_000_000, "GB"), (1_000_000, "MB"), (1_000, "KB")]
        guard let unit = units.first(where: { reference >= $0.0 }) else { return text(bytes) }
        let value = Double(bytes) / Double(unit.0)
        return value.formatted(.number.precision(.fractionLength(1)))
    }
}

/// A small button to the region whose game is downloading or running.
struct OtherRegionNote: View {
    let text: String
    let show: () -> Void

    var body: some View {
        Button(action: show) {
            Label(text, systemImage: "globe.asia.australia")
                .font(.callout)
                .padding(.horizontal, 4)
        }
        .launcherGlassButton()
        .controlSize(.small)
        .foregroundStyle(.white)
    }
}

/// Status and progress share a glass surface. Launch failures keep their warning tint and log action.
private struct FooterStatusNotice: View {
    let title: String
    let isFailure: Bool
    let showsLog: Bool
    var showsDetails = false
    var openDetails: () -> Void = {}
    let openLog: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if isFailure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            if !title.isEmpty {
                Text(verbatim: title)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
            if showsDetails {
                Button("Details", action: openDetails)
                    .buttonStyle(.link)
                    .underline()
                    .fixedSize()
                    .accessibilityLabel(Text("Launch Details"))
            }
            if showsLog {
                Button("Open Log", action: openLog)
                    .buttonStyle(.link)
                    .underline()
                    .fixedSize()
            }
        }
        .font(.callout.weight(isFailure ? .medium : .regular))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 30)
        .launcherGlass(isFailure ? .tinted(.orange.opacity(0.25)) : .regular,
            in: .rect(cornerRadius: 15, style: .continuous))
    }
}

/// A quiet fact above Play, such as the installed version or the total play time.
private struct InfoCapsule: View {
    let text: String
    let systemImage: String?

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage) }
            Text(verbatim: text)
        }
        .font(.callout)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .frame(height: 30)
        .launcherGlass(in: .capsule)
        .foregroundStyle(.white)
        .accessibilityElement(children: .ignore)
    }
}
