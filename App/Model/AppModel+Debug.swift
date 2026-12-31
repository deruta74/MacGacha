// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import LauncherCore
import GameLibrary
import Launch
import RuntimeManager

#if DEBUG
extension AppModel {
    static func debugPreview(defaults: UserDefaults) -> AppModel? {
        let region = initialRegion(defaults: defaults, locale: .current)
        let name = defaults.string(forKey: "MacGachaDebugGameState")
        let recording = defaults.string(forKey: "MacGachaDebugRecording")
        let storagePreview = defaults.bool(forKey: "MacGachaDebugStorage")
        let notice = defaults.bool(forKey: "MacGachaDebugRecoveryNotice")
        let games = LauncherGame.games(in: region)
        let model: AppModel?
        if let name, ["predownloadAvailable", "predownloading", "predownloadPaused", "predownloadReady"].contains(name) {
            let preview = preview(logLines: [], games: Dictionary(uniqueKeysWithValues:
                games.map { ($0.id, GameState(status: .installed(tag: "7.1.0"))) }), region: region)
            preview.debugLaunchRuntimesReady = true
            for game in games {
                let ready = name == "predownloadReady"
                let paused = name == "predownloadPaused"
                let info = PreDownloadInfo(state: ready ? .ready : paused ? .paused : .available, version: "7.2.0",
                    bytes: 8_400_000_000, downloaded: ready ? 8_400_000_000 : paused ? 3_528_000_000 : 0, canDelete: ready || paused)
                var overlay = PreDownloadOverlay(info: info)
                if name == "predownloading" {
                    overlay.state = .downloading(PreDownloadProgress(isResolving: false, downloaded: 3_528_000_000,
                        total: 8_400_000_000, fraction: 0.42, bytesPerSecond: 47_000_000))
                }
                preview.preDownloads[game.id] = overlay
            }
            model = preview
        } else if let name, ["sandboxUpdating", "sandboxFailed"].contains(name), let first = games.first {
            // Background Miliastra Sandbox update beside Play, or its quiet failure line.
            let installed = GameState(status: .installed(tag: "7.2.0"))
            var updating = GameState(status: .installed(tag: "7.2.0"), activity: .working(.staging, fraction: 0.42,
                bytesPerSecond: 31_000_000, downloaded: 213_800_000, total: 508_949_016))
            updating.isAutomaticSandboxUpdate = true
            updating.sandboxPhase = .downloading
            let preview = preview(logLines: [], games: Dictionary(uniqueKeysWithValues: games.map {
                ($0.id, $0.id == first.id && name == "sandboxUpdating" ? updating : installed)
            }), region: region)
            preview.debugLaunchRuntimesReady = true
            if name == "sandboxUpdating" {
                preview.gameOperation = GameOperationToken(id: first.id, generation: UUID(), isSandbox: true,
                    automaticSandboxVersion: "7.2.0.49085326")
                preview.setGameState(first.id, updating)
            }
            preview.sandboxStates[first.id] = .outdated(installed: "7.1.0.48000000", available: "7.2.0.49085326", size: 508_949_016)
            if name == "sandboxFailed" { preview.sandboxFailures[first.id] = .transport("") }
            model = preview
        } else if name == "moving", let first = games.first {
            // Copying to another drive: the move owns the operation slot, so the footer shows its phase and Cancel.
            let copying = GameState(status: .installed(tag: "7.1.0"), activity: .working(.staging, fraction: 0.42, bytesPerSecond: nil))
            model = preview(logLines: [], games: Dictionary(uniqueKeysWithValues: games.map {
                ($0.id, $0.id == first.id ? copying : GameState(status: .installed(tag: "7.1.0")))
            }), region: region)
            model?.gameOperation = GameOperationToken(id: first.id, generation: UUID(), kind: .updating, isMoving: true)
        } else if let name, let state = debugGameState(name) {
            model = preview(logLines: [], games: Dictionary(uniqueKeysWithValues: games.map { ($0.id, state) }), region: region)
        } else if let name, name.hasPrefix("busy") {
            let requested = name == "busy" ? nil : GameDefinition.find(String(name.dropFirst(5)))
            let busy = GameDefinition.inRegion(region).first { $0.family == requested?.family }?.id ?? games[0].id
            let downloading = GameState(status: .notInstalled, activity: .working(.staging, fraction: 0.12,
                bytesPerSecond: 215_500_000, downloaded: 18_100_000_000, total: 146_480_000_000))
            model = preview(rows: [], logLines: [], games: Dictionary(uniqueKeysWithValues: games.map {
                ($0.id, $0.id == busy ? downloading : GameState(status: .notInstalled))
            }), region: region)
            model?.gameOperation = GameOperationToken(id: busy, generation: UUID())
            // `-MacGachaDebugAfterCurrent genshin,starrail` queues those editions behind the busy one, in memory.
            if let queued = defaults.string(forKey: "MacGachaDebugAfterCurrent"), let preview = model {
                Task {
                    for id in queued.split(separator: ",").map(String.init) where id != busy {
                        try? await preview.queueInstallAfterCurrent(id, voices: [], at: URL(fileURLWithPath: "/tmp/MacGacha-debug"),
                            approved: true)
                    }
                }
            }
        } else if let name, name.hasPrefix("dependencies") {
            let scenario = defaults.string(forKey: "MacGachaDebugAutoUpdate")
            // The consent case is about the footer, so every game is installed and idle.
            let preview = scenario == "consent"
                ? preview(rows: [], logLines: [], games: Dictionary(uniqueKeysWithValues:
                    games.map { ($0.id, GameState(status: .installed(tag: "7.1.0"))) }), region: region)
                : preview(rows: [], logLines: [], region: region)
            if scenario == "off" { preview.globalLaunchSettings.autoUpdateDependencies = false }
            if scenario == "consent" { preview.runtimeUpdatesAwaitingConsent = Set(games.map(\.id)) }
            Task { await preview.loadDebugDependencies(installing: name == "dependenciesInstalling", autoUpdate: scenario) }
            model = preview
        } else {
            let recordingState = switch recording {
            case "capturing", "captured": "playing"
            case "finished": "ready"
            default: storagePreview ? "ready" : nil
            }
            model = debugLaunchPreview(state: name ?? recordingState, recoveryNotice: notice, region: region,
                hostsNote: defaults.bool(forKey: "MacGachaDebugHostsNote"))
        }
        if notice, let recovery = debugRecoveryNotice(in: region) { model?.recoveryNotices = [recovery] }
        if let contents = defaults.string(forKey: "MacGachaDebugHUD").flatMap(MetalHUDContents.init(rawValue:)), let model {
            // Inert in-memory HUD settings for screenshots of the settings sheet.
            for game in GameDefinition.all {
                var settings = model.launchSettings(for: game.id)
                settings.metalHUD = true; settings.metalHUDContents = contents
                settings.metalHUDElements = [.fps, .frameinterval, .frameintervalgraph, .gputime]
                settings.metalHUDPosition = .bottomRight; settings.metalHUDSize = .large
                model.launchSettingsCache[game.id] = settings
            }
        }
        if let name = defaults.string(forKey: "MacGachaDebugWineProfile"), let model {
            for game in GameDefinition.all {
                var settings = model.launchSettings(for: game.id)
                settings.profileSlot = 2
                model.launchSettingsCache[game.id] = settings
                model.renameProfile(game.id, .second, name: name)
            }
        }
        if name == "update", let model, let game = games.first, defaults.bool(forKey: "MacGachaDebugPlayAfterUpdate") {
            model.setPlayAfterUpdate(true, for: game.id)
            let token = GameOperationToken(id: game.id, generation: UUID(), kind: .updating,
                notificationCompletion: .updateFinished, isDownload: true)
            model.gameOperation = token
            model.bindPlayAfterUpdate(token, requestID: model.updatePlay?.id)
            model.setGameState(game.id, GameState(status: .updateAvailable(from: "7.1.0", to: "7.2.0"),
                activity: .working(.staging, fraction: 0.42, bytesPerSecond: 31_000_000,
                    downloaded: 213_800_000, total: 508_949_016)))
        }
        if name == "update", let model, let game = games.first, defaults.bool(forKey: "MacGachaDebugUpdateReady"),
            var record = model.gameRecord(game.id) {
            model.debugLaunchRuntimesReady = true
            model.setPlayAfterUpdate(true, for: game.id)
            let build = InstalledBuild(tag: "7.2.0", buildID: "preview", categories: [], voices: [])
            record.installed = build
            model.updatePlay?.phase = .ready(build)
            model.applyLocalGameRecord(record, id: game.id, status: .installed(tag: build.tag))
        }
        if storagePreview, let model {
            // These candidates have no filesystem targets.
            let gb: Int64 = 1_000_000_000
            model.storage = StorageSnapshot(editions: [
                EditionStorage(id: "genshin", game: .available(98 * gb), prefixes: .available(gb * 12 / 10), preDownload: .available(84 * gb / 10)),
                EditionStorage(id: "starrail", game: .available(71 * gb), prefixes: .available(gb * 9 / 10), preDownload: .available(0)),
                EditionStorage(id: "zzz", game: .unavailable, prefixes: .available(gb * 11 / 10), preDownload: .available(0)),
            ], runtimes: .available(46 * gb / 10), logs: .available(120_000_000), artCache: .available(310_000_000),
                eventsCache: .available(2_000_000), candidates: [
                    .previewRecording(game: "genshin", recordedAt: Date(timeIntervalSince1970: 1_798_054_714), bytes: 248_000_000),
                    .previewRecording(game: "zzz", recordedAt: Date(timeIntervalSince1970: 1_798_058_314), bytes: 164_000_000)
                ])
        }
        if let model, storagePreview || recording != nil {
            model.previewRecordings = true
            model.recordingsStatus = RecordingsOverview(count: 3, bytes: 412_000_000)
            if let recording, let game = model.launchSlotOwner ?? games.first?.id {
                let profile = DebugModeSettings.Profile(rawValue: recording) ?? .standard
                model.globalLaunchSettings.debugMode = DebugModeSettings(enabled: true, profile: profile)
                if recording == "finished" {
                    model.previewFinishedRecordingGame = game
                } else if model.launchSlotOwner == game, model.launchStates[game] == .running {
                    model.recordingActivities[game] = LaunchRecordingActivity(name: "\(game)-20261223-175834",
                        profile: profile, reduced: false, canCaptureFreeze: recording != "capturing")
                    if recording == "capturing" { model.freezeCaptureStates[game] = .capturing }
                    if recording == "captured" { model.freezeCaptureStates[game] = .captured(processes: 3) }
                }
            }
        }
        if let model, let sample = defaults.string(forKey: "MacGachaDebugSurroundPreview"),
            ["available", "installed"].contains(sample) {
            // Inert game settings preview. Never open a runtime store or unpack an archive.
            let id = defaults.string(forKey: "MacGachaDebugGame") ?? "genshin"
            model.globalLaunchSettings.debugMode = DebugModeSettings(enabled: true, profile: .sound)
            var settings = model.launchSettings(for: id)
            settings.backend = .d3dmetal
            settings.surroundSound = true
            settings.surroundSystemSpatial = sample == "installed"
            settings.surroundLowLatency = sample == "installed"
            model.launchSettingsCache[id] = settings
            Task {
                await model.launchOptionState.loadTask?.value
                model.manifest = try? await BundledRuntimeManifest.load(arguments: [])
                if sample == "installed", let component = try? InstalledComponent(kind: .surroundAudio,
                    version: SurroundPreview.component.version.rawValue, installedAt: .distantPast,
                    source: .download, archiveDigest: SurroundPreview.component.sha256, isLocalDraft: true) {
                    model.installed = [component]
                    model.launchOptionState.values[id] = LaunchOptions(surroundPreview: true)
                }
            }
        }
        if defaults.bool(forKey: "MacGachaDebugPlayTime") {
            // Inert sample totals for screenshots: 42 h in all, last session 1 h 20 min a day ago.
            let json = #"{"totalSeconds":151320,"lastSessionSeconds":4800,"lastPlayed":\#(Date.now.timeIntervalSinceReferenceDate - 86_400)}"#
            if let summary = try? JSONDecoder().decode(PlayTimeSummary.self, from: Data(json.utf8)) {
                model?.playTimeSummaries = Dictionary(uniqueKeysWithValues: GameDefinition.all.map { ($0.id, summary) })
            }
        }
        return model
    }

    /// Debug-only stand-in for catalog r3: MacGacha Wine 11.20 is recommended for both
    /// graphics layers, ahead of every bundle the app ships today. The shipped manifest and
    /// the published catalog stay untouched. `newerGraphics` adds an invented later D3DMetal
    /// for the import-offer screenshots only.
    private static func debugManifest(_ bundled: RuntimeManifest, newerGraphics: Bool) throws -> RuntimeManifest {
        func variant(of id: String, as newID: String, version: String) throws -> RuntimeComponent {
            guard let original = bundled.components.first(where: { $0.id.rawValue == id }),
                var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any] else {
                throw LauncherError.io("Debug runtime component is missing")
            }
            json["id"] = newID; json["version"] = version
            return try JSONDecoder().decode(RuntimeComponent.self, from: JSONSerialization.data(withJSONObject: json))
        }
        var components = bundled.components
        var bundles = bundled.bundles
        if newerGraphics {
            // After the active bundle: a preview model reads the full manifest, where the
            // first bundle per graphics layer is what Play needs. The offer never blocks Play.
            components.append(try variant(of: "d3dmetal-4.0b3", as: "d3dmetal-4.0b4", version: "4.0b4"))
            bundles.insert(try RuntimeBundle(id: SafeIdentifier("d3dmetal-wine11.20mg1.0-gptk4.0b4"), displayName: "D3DMetal",
                summary: "MacGacha Wine 11.20 · Apple D3DMetal 4.0 beta 4", backend: .d3dmetal,
                components: [SafeIdentifier("wine-11.20-macgacha-1.0"), SafeIdentifier("d3dmetal-4.0b4")]), at: 2)
        }
        return try RuntimeManifest(components: components, bundles: bundles)
    }

    /// A mix of states over the debug catalog: both graphics layers on our Wine, the older
    /// builds still on disk, a missing helper and an extra. `-MacGachaDebugAutoUpdate` picks
    /// one automatic-update moment for the DXMT card (`installing`, `waiting`, `keeping`,
    /// `off`), the D3DMetal card (`offered`, `declined`) or the footer (`consent`).
    private func loadDebugDependencies(installing: Bool, autoUpdate: String?) async {
        let offer = autoUpdate == "offered" || autoUpdate == "declined"
        guard let bundled = try? await BundledRuntimeManifest.load(),
            let manifest = try? Self.debugManifest(bundled, newerGraphics: offer),
            var snapshot = try? await RuntimeCatalogService(baseline: manifest).snapshot() else { return }
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func component(_ id: String) -> InstalledComponent? {
            guard let item = manifest.components.first(where: { $0.id.rawValue == id }) else { return nil }
            return try? InstalledComponent(kind: item.kind, version: item.version.rawValue, installedAt: date, source: .download)
        }
        let digest = try! Digest(algorithm: .sha256, hex: String(repeating: "0", count: 64))
        let root = URL(fileURLWithPath: "/var/empty")
        let ours = "dxmt-wine11.20mg1.0-dxmt0.80", crossover = "dxmt-wine11.0cx-dxmt0.80"
        let ourMetal = "d3dmetal-wine11.20mg1.0-gptk4.0b3", oldMetal = "d3dmetal-wine11.20-gptk4.0b3"
        var bundles = [ours, crossover, ourMetal]
        var working: [String: RowState] = installing ? ["genshin-fps-unlock-2": .working(phase: .staging, fraction: 0.42)] : [:]
        var selections = snapshot.selections
        func use(_ id: String, for backend: RuntimeBackend) {
            selections.bundles[backend] = RuntimeCatalogSelection(id: try! SafeIdentifier(id))
        }
        use(ours, for: .dxmt); use(ourMetal, for: .d3dmetal)
        switch autoUpdate {
        case "installing":
            use(crossover, for: .dxmt); bundles = [crossover, ourMetal]
            working[ours] = .working(phase: .staging, fraction: 0.42)
            dependencyAutoUpdates["bundle-dxmt"] = .installing(id: ours)
        case "waiting":
            use(crossover, for: .dxmt)
            dependencyAutoUpdates["bundle-dxmt"] = .waitingToActivate(id: ours)
        case "keeping":
            dependencyAutoUpdates["bundle-dxmt"] = .keepingPrevious(id: crossover)
        case "off":
            use(crossover, for: .dxmt); bundles = [crossover, ourMetal]
        case "offered":
            dependencyAutoUpdates["bundle-d3dmetal"] = .graphicsUpdateOffered(id: "d3dmetal-wine11.20mg1.0-gptk4.0b4")
        case "declined":
            dependencyAutoUpdates["bundle-d3dmetal"] = .graphicsUpdateDeclined(id: "d3dmetal-wine11.20mg1.0-gptk4.0b4")
        case "consent":
            // The selection already names the new bundle here, so the existing setup plan
            // lists it. The real coordinator decides how the pending update reaches the plan.
            bundles = [ours, oldMetal]
        default: break
        }
        snapshot = (try? snapshot.replacingSelections(selections)) ?? snapshot
        applyRuntimeCatalog(snapshot)
        debugRuntimeState(
            installed: ["jadeite-4.1.0", "steam-shim-proton-10.0-4", "surround-audio-wine-11.20-1"].compactMap(component),
            bundles: Dictionary(uniqueKeysWithValues: bundles.map { id in (id, InstalledRuntimeBundle(id: try! SafeIdentifier(id),
                root: root, wineBinary: root, digest: digest, source: id.hasPrefix("d3dmetal") ? .importFromGPTK : .download)) }),
            working: working)
    }

    private static func debugGameState(_ name: String) -> GameState? {
        let time = ContinuousClock.now
        let eta = GameTiming(phaseStarted: time.advanced(by: .seconds(-60)), lastAdvance: time,
            remaining: .seconds(12 * 60), hasFraction: true)
        return switch name {
        case "preparing": GameState(status: .notInstalled, activity: .resolving)
        case "progress": GameState(status: .notInstalled, activity: .working(.staging, fraction: 0.42, bytesPerSecond: 47_000_000, downloaded: 57_300_000_000, total: 136_500_000_000), timing: eta)
        case "verifying": GameState(status: .installed(tag: "7.1.0"), activity: .working(.verifying, fraction: 0.42, bytesPerSecond: nil), timing: eta)
        case "installingSlow": GameState(status: .notInstalled, activity: .working(.committing, fraction: nil, bytesPerSecond: nil),
            timing: GameTiming(phaseStarted: time.advanced(by: .seconds(-180)), lastAdvance: time.advanced(by: .seconds(-180)), remaining: nil, hasFraction: false))
        case "downloadStalled": GameState(status: .notInstalled, activity: .working(.staging, fraction: 0.42, bytesPerSecond: 0, downloaded: 57_300_000_000, total: 136_500_000_000),
            timing: GameTiming(phaseStarted: time.advanced(by: .seconds(-60)), lastAdvance: time.advanced(by: .seconds(-45)), remaining: .seconds(12 * 60), hasFraction: true))
        case "parts": GameState(status: .paused(.install), activity: .needsApproval(required: 150_000_000_000, available: 60_000_000_000))
        case "install": GameState(status: .notInstalled)
        case "resume": GameState(status: .paused(.update))
        case "uninstall": GameState(status: .uninstallPaused)
        case "update": GameState(status: .updateAvailable(from: "7.1.0", to: "7.2.0"))
        case "location": GameState(status: .locationUnavailable(URL(fileURLWithPath: "/Volumes/Games SSD/MacGacha/Genshin Impact")))
        case "installed": GameState(status: .installed(tag: "7.1.0"))
        default: nil
        }
    }

    /// Inert screenshot data: no launch, filesystem mutation or recovery is run.
    static func debugLaunchPreview(state name: String?, recoveryNotice: Bool, region: Region = .global, hostsNote: Bool = false) -> AppModel? {
        let redirects = HostsFileRedirects(entries: [
            .init(host: "globaldp-prod-cn01.juequling.com", address: "0.0.0.0"),
            .init(host: "log-upload.mihoyo.com", address: "::")
        ], totalCount: 2)
        let state: LaunchUIState?
        switch name {
        case "playing": state = .running
        case "launching": state = .starting(.prepare)
        case "launchFailed": state = .failed(LaunchFailureInfo(stage: .watch,
            message: String(localized: "The game closed during startup."), hasLog: true, unverifiedBuild: false))
        case "launchOffline": state = .failed(LaunchFailureInfo(stage: .watch,
            message: String(localized: "The game closed during startup."), hasLog: true, unverifiedBuild: false, cause: .antiCheatOffline))
        case "launchHostsBlocked": state = .failed(LaunchFailureInfo(stage: .watch,
            message: String(localized: "The game closed during startup."), hasLog: true, unverifiedBuild: false,
            cause: .hostsFileRedirect, diagnosis: LaunchDiagnosis(reason: .network, previous: nil, attempted: nil),
            hostsFileRedirects: redirects))
        case "launchDiagnosed": state = .failed(LaunchFailureInfo(stage: .watch,
            message: String(localized: "The game closed during startup."), hasLog: true, unverifiedBuild: false,
            diagnosis: debugLaunchDiagnosis()))
        case "recoveryNeeded": state = .recoveryNeeded(String(localized: "MacGacha is putting the game's files back. You can play when it's done."))
        default: state = nil
        }
        // `ready` is an idle installed game with every runtime present, so the footer shows Play.
        guard state != nil || recoveryNotice || name == "ready" || name == "launchFrozen" else { return nil }
        var history = LaunchHistorySnapshot()
        if name == "playing" || name == "launchFrozen", let fixture = debugLaunchDiagnosis(), let configuration = fixture.attempted {
            for game in LauncherGame.games(in: region) {
                history.successful[game.id] = fixture.previous
                history.recent[game.id] = RecentLaunch(sessionID: UUID(), configuration: configuration,
                    endedAt: name == "playing" ? nil : Date(timeIntervalSinceReferenceDate: 816_100_000),
                    freezeStage: name == "playing" ? nil : .worldLoading)
            }
        }
        let model = AppModel.preview(logLines: [], games: Dictionary(uniqueKeysWithValues:
            LauncherGame.games(in: region).map { ($0.id, GameState(status: .installed(tag: debugVersion($0.id)))) }),
            region: region, launchHistory: history)
        model.debugLaunchRuntimesReady = true
        for game in LauncherGame.games(in: region) {
            model.launchStates[game.id] = state
            if name == "launchHostsBlocked" || (name == "playing" && hostsNote) {
                model.launchHostsFileRedirects[game.id] = redirects
            }
        }
        let owner = LauncherGame.games(in: region)[1].id
        if ["playing", "launching", "recoveryNeeded"].contains(name) { model.launchSlotOwner = owner }
        if name == "playing" || name == "launching" { model.liveLaunchGames.insert(owner) }
        if recoveryNotice, let notice = debugRecoveryNotice(in: region) { model.recoveryNotices = [notice] }
        return model
    }

    /// Current game versions, so screenshots show believable version capsules.
    private static func debugVersion(_ id: String) -> String {
        if id.hasPrefix("genshin") { return "7.2.0" }
        if id.hasPrefix("starrail") { return "4.7.0" }
        if id.hasPrefix("zzz") { return "3.4.0" }
        if id == "hi3-cn" { return "9.2.0" }
        if HonkaiImpactServer(rawValue: id) != nil { return "9.1.0" }
        return "1.0.0"
    }

    /// A failed attempt after a runtime and backend switch, compared with a good D3DMetal session.
    private static func debugLaunchDiagnosis() -> LaunchDiagnosis? {
        guard let digest = try? Digest(algorithm: .sha256, hex: String(repeating: "a", count: 64)),
            let newDigest = try? Digest(algorithm: .sha256, hex: String(repeating: "b", count: 64)) else { return nil }
        var settings = LaunchSettings.defaults(for: "genshin")
        settings.backend = .d3dmetal
        let previous = LaunchConfiguration(gameBuild: "7.1.0", bundleID: "d3dmetal-wine11.20mg1.0-gptk4.0b3",
            runtimeProfileID: "d3dmetal-wine11.20mg1.0-gptk4.0b3", runtimeDigest: digest,
            componentIDs: ["wine-11.20-macgacha-1.0", "d3dmetal-4.0b3"], compatibilityComponentIDs: [:], recipeVersion: 1,
            settings: settings, gameModeEnabled: true,
            environment: LaunchEnvironment(macOSVersion: "26.5.2", macOSBuild: "25F80", appVersion: "0.5.0", legacy: true))
        settings.backend = .dxmt
        let attempted = LaunchConfiguration(gameBuild: "7.2.0", bundleID: "dxmt-wine11.22mg1.0-dxmt0.80",
            runtimeProfileID: "dxmt-wine11.22mg1.0-dxmt0.80", runtimeDigest: newDigest,
            componentIDs: ["wine-11.22-macgacha-1.0", "dxmt-0.80"], compatibilityComponentIDs: [:], recipeVersion: 1,
            settings: settings, gameModeEnabled: true,
            environment: LaunchEnvironment(macOSVersion: "27.3.0", macOSBuild: "26C62", appVersion: "0.5.1", legacy: false))
        guard let configuration = try? JSONEncoder().encode(previous),
            let wrapped = try? JSONSerialization.jsonObject(with: configuration) else { return nil }
        let object: [String: Any] = ["sessionID": "C2579465-61CA-4445-8C35-F00FF1395516",
            "endedAt": Date(timeIntervalSinceReferenceDate: 816_000_000).timeIntervalSinceReferenceDate, "configuration": wrapped]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
            let successful = try? JSONDecoder().decode(SuccessfulLaunch.self, from: data) else { return nil }
        return LaunchDiagnosis(reason: .unknown, previous: successful, attempted: attempted, retryID: UUID())
    }

    private static func debugRecoveryNotice(in region: Region) -> RecoveryNotice? {
        let game = LauncherGame.games(in: region)[1].id
        let json = """
        {"id":"C2579465-61CA-4445-8C35-F00FF1395516","game":"\(game)",\
        "movedTo":["file:///Volumes/Games/MacGacha/.macgacha-recovery/example/crashreport.exe"]}
        """
        return try? JSONDecoder().decode(RecoveryNotice.self, from: Data(json.utf8))
    }
}
#endif
