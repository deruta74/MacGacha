// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import GameLibrary
import Launch
import LauncherCore
import SwiftUI

/// The launcher window: the selected game's art fills it, with a glass rail on the left
/// and the game's primary action bottom-right, like HoYoPlay.
struct RootView: View {
    @Environment(AppModel.self) private var model
    /// The last game opened or started (`AppModel.selectedGameKey`). App storage, not
    /// scene storage: window restoration is off, so scene storage forgot it on every launch.
    @AppStorage(AppModel.selectedGameKey) private var selectedID = LauncherGame.all[0].id
    @State private var panel: Panel?
    @State private var gameSheet: GameSheet?
    /// On by default like HoYoPlay; Reduce Motion starts with still images instead.
    @AppStorage("animatedBackgrounds") private var animatedSetting = true
    @AppStorage("animatedBackgroundsChosen") private var animatedChosen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var selection = BackgroundSelection(clock: ContinuousClock())
    @State private var images = ArtImageCache()
    /// The slide on screen: it follows the selection only once its image has loaded,
    /// so the background and its highlights button always change together.
    @State private var shownSlide: GameBackground?
    /// The game `shownSlide` belongs to, so a switch never shows another game's slide.
    @State private var shownSlideGameID: String?
    /// The previous game's picture while the next one fades in over it: a crossfade of two
    /// half-transparent layers would dip the window to its dark ground.
    @State private var outgoing: OutgoingBackdrop?
    @State private var incomingVisible = true
    /// Sheets size themselves from the window, so they grow and shrink with it.
    @State private var windowHeight: CGFloat = 720

    /// The rail shows one region; a selection from the other region falls back to its first game.
    private var game: LauncherGame {
        model.launcherGame(for: selectedID)
    }

    /// Reduce Motion only changes the default; an explicit choice always wins.
    private var animated: Binding<Bool> {
        Binding(
            get: { animatedChosen ? animatedSetting : (animatedSetting && !reduceMotion) },
            set: { animatedSetting = $0; animatedChosen = true }
        )
    }

    private struct SelectionInputs: Equatable {
        let region: Region
        let gameID: String
        let backgrounds: [GameBackground]
        let animated: Bool
        let reduceMotion: Bool
    }

    private var selectionInputs: SelectionInputs {
        SelectionInputs(region: model.region, gameID: game.id, backgrounds: model.launcherArt(for: game.id)?.backgrounds ?? [],
            animated: animated.wrappedValue, reduceMotion: reduceMotion)
    }

    /// The selected slide once its image is decoded; until then the previous slide stays.
    private var readySlide: GameBackground? {
        guard selection.slidesGameID == game.id, let current = selection.slides?.current, images.image(current.image) != nil else { return nil }
        return current
    }

    private func updateWindowState() {
        selection.setWindow(active: activeState != .inactive, visible: scenePhase == .active)
    }

    /// The shown slide when it belongs to this game, else the decoded selection.
    private var currentSlide: GameBackground? {
        shownSlideGameID == game.id ? shownSlide : readySlide
    }

    /// The plain tint is only for games without art; with art, an unchosen still stays clear.
    private var showsTint: Bool { (model.launcherArt(for: game.id)?.backgrounds ?? []).isEmpty }

    /// A rail click keeps the current picture as a layer and hides the next game's
    /// backdrop until its picture can fade in over it.
    private func select(_ id: String) {
        guard id != game.id else { return }
        if outgoing == nil || incomingVisible {
            // The image cache releases this game's art on the switch, so keep the decoded images.
            outgoing = OutgoingBackdrop(game: game, still: images.image(currentSlide?.image),
                theme: images.image(currentSlide?.theme), showsTint: showsTint)
        }
        incomingVisible = false
        selectedID = id
    }

    private func revealIncomingIfReady() {
        guard let leaving = outgoing, !incomingVisible, currentSlide != nil || showsTint else { return }
        revealIncoming(replacing: leaving.token)
    }

    private func revealIncoming(replacing token: UUID) {
        guard outgoing?.token == token, !incomingVisible else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { incomingVisible = true } completion: {
            if outgoing?.token == token { outgoing = nil }
        }
    }

    var body: some View {
        ZStack {
            // An entry's video joins only once its own still is on screen, so the still, theme
            // and highlights never lag behind the motion. Switch animations are explicit below.
            ZStack {
                if let outgoing {
                    OutgoingBackdropView(backdrop: outgoing)
                        .id(outgoing.token)
                        .transition(.identity)
                }
                GameBackdrop(game: game, video: selection.video.flatMap { $0.background == shownSlide ? $0 : nil }, slide: currentSlide,
                    images: images, crossfade: selection.allowsCrossfade, showsTint: showsTint) { selection.setPlaybackState($0, for: $1) }
                    .id(game.id)
                    .transition(.identity)
                    .opacity(incomingVisible ? 1 : 0)
            }
            NewYearBackdrop(active: activeState != .inactive && scenePhase == .active
                && panel == nil && gameSheet == nil && !model.launchedHidden,
                animatedBackgrounds: animated.wrappedValue)
            if let slides = selection.slides, !slides.dotIDs.isEmpty, let shown = shownSlide {
                BackgroundDots(ids: slides.dotIDs, current: shown.id,
                    onHover: { id, inside in if inside { selection.hoverDot(id) } else { selection.leaveDot(id) } },
                    onSelect: { selection.clickDot($0) })
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            HStack(alignment: .bottom, spacing: 0) {
                GameRail(selectedID: Binding(get: { game.id }, set: { select($0) }), panel: $panel)
                    .padding(.leading, 12)
                    .padding(.top, 40) // below the window's traffic lights
                    .padding(.bottom, 12)
                    .frame(maxHeight: .infinity)
                if let card = CatalogGame(rawValue: game.id) {
                    VStack(alignment: .trailing, spacing: 12) {
                        Text(game.name).font(.largeTitle.bold()).foregroundStyle(.white)
                        Link(destination: card.website) {
                            if model.gameArt[game.id]?.reservationOpen == true {
                                Text("Pre-register")
                            } else {
                                Text("Official website")
                            }
                        }
                        .snowCap()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    GameFooter(game: game, art: model.launcherArt(for: game.id), highlights: currentSlide?.highlights,
                        images: images, panel: $panel, gameSheet: $gameSheet, animated: animated,
                        slideHasVideo: currentSlide?.video != nil)
                        // A fresh footer per game, so a confirmation opened for one game can't act on another.
                        .id(game.id)
                        // The old footer leaves at once, so two sets of cards never overlap.
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                        .padding(24)
                }
            }
            // Only the footer animates with the switch; the backdrop fades explicitly.
            .animation(.smooth(duration: 0.35), value: game.id)
        }
        .modifier(NewYearAppearance(animatedBackgrounds: animated.wrappedValue))
        .onChange(of: selectionInputs, initial: true) { old, new in
            if old.gameID != new.gameID || old.region != new.region { shownSlide = nil; shownSlideGameID = nil }
            images.preload(new.backgrounds.flatMap { [$0.image, $0.theme, $0.highlights?.image, $0.highlights?.hoverImage].compactMap { $0 } })
            selection.update(region: new.region, gameID: new.gameID, backgrounds: new.backgrounds,
                animated: new.animated, reduceMotion: new.reduceMotion)
            revealIncomingIfReady()
        }
        .onChange(of: readySlide, initial: true) {
            if let readySlide { shownSlide = readySlide; shownSlideGameID = game.id } else if selection.slides == nil { shownSlide = nil; shownSlideGameID = nil }
            revealIncomingIfReady()
        }
        // A picture that never decodes must not hide the next game: reveal it anyway.
        .task(id: outgoing?.token) {
            guard let token = outgoing?.token else { return }
            try? await Task.sleep(for: .seconds(1))
            revealIncoming(replacing: token)
        }
        // Resting on a dot selects it after a short delay; moving away cancels the token.
        .task(id: selection.dotHover) {
            guard let hover = selection.dotHover else { return }
            do { try await ContinuousClock().sleep(until: hover.deadline) } catch { return }
            selection.selectHoveredDot(if: hover)
        }
        .onChange(of: images.failed) { _, failed in
            for url in failed { selection.setStillImageFailed(url) }
        }
        .onChange(of: activeState, initial: true) { updateWindowState() }
        .onChange(of: scenePhase) { updateWindowState() }
        .ignoresSafeArea()
        .frame(minWidth: 960, minHeight: 540)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { windowHeight = $0 }
        // One sheet for all three tabs: switching tabs changes `panel` without closing it.
        .sheet(isPresented: Binding(get: { panel != nil }, set: { if !$0 { panel = nil } })) {
            MaintenanceSheet(tab: Binding(get: { panel ?? .dependencies }, set: { panel = $0 }))
        }
        .sheet(item: $gameSheet) { sheet in
            switch sheet {
            case .profileName(let id, let profile):
                ProfileNameSheet(gameID: id, profile: profile)
            case .install(let id):
                InstallSheet(game: Self.game(id), installRoot: model.installRoot)
            case .voices(let id):
                VoicePacksSheet(game: Self.game(id))
            case .settings(let id):
                // 500 pt in the default 720 pt window.
                GameSettingsSheet(game: Self.game(id), maxHeight: max(320, windowHeight - 220))
            case .launchDetails(let id):
                LaunchDetailsSheet(game: Self.game(id))
            case .wishExport(let id):
                WishExportSheet(game: Self.game(id))
            case .recording(let item):
                SaveRecordingSheet(recording: item)
            case .setup(let id):
                RuntimeSetupSheet(game: Self.game(id)) { panel = .dependencies }
            case .rosetta(let id):
                RosettaSheet(game: Self.game(id))
            }
        }
        // While a panel is open, its sheet presents the consent and import flow instead.
        .modifier(RuntimeFlowSheets(active: panel == nil && gameSheet == nil))
        .modifier(ShortcutProfileChoice())
        .alert("Something went wrong", isPresented: errorBinding, presenting: model.lastError) { _ in
            Button("OK", role: .cancel) { model.dismissError() }
        } message: { message in
            Text(message)
        }
        .alert(recoveryTitle, isPresented: recoveryBinding, presenting: model.recoveryNotices.first) { notice in
            Button("Show in Finder") {
                model.revealRecovery(notice)
                model.acknowledge(notice)
            }
            Button("OK", role: .cancel) { model.acknowledge(notice) }
        } message: { notice in
            Text(recoveryMessage(notice))
        }
        // Errors, recovery notices, panels and game sheets come first.
        .modifier(MoveSuggestionAlerts(blocked: model.lastError != nil || !model.recoveryNotices.isEmpty || panel != nil || gameSheet != nil))
        // A sheet belongs to one game; once its region is hidden it must not act on it.
        .onChange(of: model.region) { gameSheet = nil }
        .onChange(of: model.selectedHonkaiServer) { old, new in
            guard selectedID == old.rawValue else { return }
            gameSheet = nil
            selectedID = new.rawValue
        }
        // Clicking a notification selects its game. The model has already switched the region.
        // A click that launched the app arrives before this view exists, so it is read on appear too.
        .onChange(of: model.notificationSelection, initial: true) { _, selection in
            guard let selection else { return }
            panel = nil
            gameSheet = nil
            selectedID = selection.gameID
            // Handled once, so reopening the window later doesn't jump back to it.
            model.notificationSelection = nil
        }
        #if DEBUG
        .onAppear(perform: applyDebugLaunchArguments)
        #endif
    }

    #if DEBUG
    /// Debug builds only: `-MacGachaDebugGame starrail -MacGachaDebugPanel dependencies` (or `-MacGachaDebugSheet install`,
    /// or `-MacGachaDebugSettings YES`) opens a state directly, for screenshots without clicking through the UI.
    private func applyDebugLaunchArguments() {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: "MacGachaDebugGame"),
            model.launcherCards.contains(where: { $0.id == id }) || GameDefinition.find(id)?.region == model.region {
            model.rememberHonkaiServer(for: id)
            selectedID = id
        }
        if let name = defaults.string(forKey: "MacGachaDebugPanel") {
            panel = Panel(rawValue: name)
        }
        if defaults.bool(forKey: "MacGachaDebugSettings") { openSettings() }
        if let path = defaults.string(forKey: "MacGachaDebugSnapshot") { Self.snapshotWindows(to: path) }
        guard GameDefinition.find(selectedID) != nil else { return }
        switch defaults.string(forKey: "MacGachaDebugSheet") {
        case "install": gameSheet = .install(selectedID)
        case "voices" where GameDefinition.find(selectedID)?.voices.isEmpty == false: gameSheet = .voices(selectedID)
        case "settings": gameSheet = .settings(selectedID)
        case "setup": gameSheet = .setup(selectedID)
        case "rosetta": gameSheet = .rosetta(selectedID)
        case "wishExport": gameSheet = .wishExport(selectedID)
        case "launchDetails": gameSheet = .launchDetails(selectedID)
        case "recording": gameSheet = model.savableRecording(for: selectedID).map(GameSheet.recording)
        default: break
        }
    }

    /// `-MacGachaDebugSnapshot /tmp/shot` writes each visible window (sheets included) to
    /// `/tmp/shot-<n>.png` after the UI settles, without screen-recording permission.
    private static func snapshotWindows(to path: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            for (index, window) in NSApp.windows.filter(\.isVisible).enumerated() {
                guard let view = window.contentView?.superview ?? window.contentView,
                    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(path)-\(index).png"))
            }
        }
    }
    #endif

    static func game(_ id: String) -> LauncherGame {
        LauncherGame.all.first { $0.id == id } ?? LauncherGame.all[0]
    }

    private var recoveryTitle: Text {
        guard let notice = model.recoveryNotices.first else { return Text(verbatim: "") }
        return Text("\(Self.game(notice.game).name) files were kept aside", comment: "Alert title; the argument is the game's name")
    }

    private func recoveryMessage(_ notice: RecoveryNotice) -> String {
        String(localized: """
            While \(Self.game(notice.game).name) was running, it made a new copy of a file MacGacha had set aside. \
            The game folder keeps the new file. The older copy is in a recovery folder, so nothing was lost.
            """, comment: "The argument is the game's name")
    }

    // An error alert wins; the notice waits until it's dismissed.
    private var recoveryBinding: Binding<Bool> {
        Binding(get: { model.lastError == nil && !model.recoveryNotices.isEmpty }, set: { _ in })
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.lastError != nil }, set: { if !$0 { model.dismissError() } })
    }
}

/// The consent sheet comes first; the import sheet opens only once consent is settled.
/// SwiftUI presents one sheet per surface, so the frontmost surface owns this flow.
struct RuntimeFlowSheets: ViewModifier {
    @Environment(AppModel.self) private var model
    let active: Bool

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { active ? model.consentRequest : nil }, set: { _ in })) { request in
                // Only the sheet's own buttons answer consent; it can't be dismissed otherwise.
                ConsentSheet(request: request)
            }
            .sheet(isPresented: Binding(
                get: { active && model.importState != nil && model.consentRequest == nil },
                set: { if !$0 { model.cancelImport() } }
            )) {
                GPTKImportSheet()
            }
    }
}

#Preview {
    RootView()
        .environment(AppModel.preview())
        .frame(width: 1100, height: 620)
}

/// Asks before quitting while a game runs: the game's connection goes through MacGacha.
enum QuitConfirmation {
    @MainActor static func present(gameName: String, completion: @escaping @MainActor (NSApplication.TerminateReply) -> Void) {
        let alert = NSAlert()
        alert.messageText = String(localized: "\(gameName) is running", comment: "Quit confirmation title; the argument is the game's name")
        alert.informativeText = String(localized: "If you quit MacGacha, the game loses its connection and will need to be restarted.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        completion(alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel)
    }
}

private struct OutgoingBackdrop {
    let game: LauncherGame
    let still: NSImage?
    let theme: NSImage?
    let showsTint: Bool
    let token = UUID()
}

/// The previous game's still picture, theme and scrim, layered as `GameBackdrop` draws them.
private struct OutgoingBackdropView: View {
    let backdrop: OutgoingBackdrop

    var body: some View {
        ZStack(alignment: .bottom) {
            if backdrop.showsTint || backdrop.still != nil {
                LinearGradient(colors: [backdrop.game.deepTint, backdrop.game.deepTint.mix(with: .black, by: 0.5)],
                    startPoint: .top, endPoint: .bottom)
            }
            ForEach(Array([backdrop.still, backdrop.theme].compactMap { $0 }.enumerated()), id: \.offset) { _, image in
                Color.clear
                    .overlay { Image(nsImage: image).resizable().scaledToFill() }
                    .clipped()
            }
            if backdrop.showsTint || backdrop.still != nil {
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 260)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Offers, once per adoption, to move a game out of another app's data.
struct MoveSuggestionAlerts: ViewModifier {
    @Environment(AppModel.self) private var model
    let blocked: Bool
    // Installations whose offer was postponed or couldn't start. They are offered
    // again on the next launch; Move… in the game menu stays available meanwhile.
    @State private var postponed: Set<MoveSuggestionKey> = []
    @State private var failure: MoveSuggestionFailure?
    // The offer on screen. Each offer gets its own presentation, so the next
    // one appears after the previous alert has actually closed.
    @State private var presented: GameMoveSuggestion?
    // The next offer waits until an accepted one has started its move or reported why not.
    @State private var accepting = false

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: offerBinding, presenting: presented) { offer in
                Button("Move to Games Folder") {
                    postponed.insert(offer.key)
                    accepting = true
                    Task {
                        let result = await model.acceptMoveSuggestion(offer)
                        if let reason = MoveSuggestionFailure(result, gameID: offer.gameID) { failure = reason }
                        accepting = false
                    }
                }
                Button("Keep It There") { model.declineMoveSuggestion(offer) }
                Button("Not Now", role: .cancel) { postponed.insert(offer.key) }
            } message: { offer in
                Text(message(offer))
            }
            .alert(failureTitle, isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }), presenting: failure) { _ in
                Button("OK", role: .cancel) { failure = nil }
            } message: { failure in
                Text(failure.message)
            }
            .alert(completionTitle, isPresented: completionBinding, presenting: model.moveCompletion) { done in
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([done.folder])
                    model.moveCompletion = nil
                }
                Button("OK", role: .cancel) { model.moveCompletion = nil }
            } message: { done in
                if let original = done.originalFolder {
                    Text("The game is now in \((done.folder.path as NSString).abbreviatingWithTildeInPath). Check the files left in \((original.path as NSString).abbreviatingWithTildeInPath) before deleting anything.")
                } else {
                    Text("It's now in \((done.folder.path as NSString).abbreviatingWithTildeInPath).",
                        comment: "Alert message after a game was moved; the argument is a folder path")
                }
            }
            .onChange(of: next?.key, initial: true) { presentNext() }
    }

    // Waits for other alerts and sheets, so a quick move doesn't hide behind them.
    private var completionBinding: Binding<Bool> {
        Binding(get: { model.moveCompletion != nil && !blocked && presented == nil && failure == nil },
            set: { if !$0 { model.moveCompletion = nil } })
    }

    private var completionTitle: Text {
        guard let done = model.moveCompletion else { return Text(verbatim: "") }
        return Text("\(RootView.game(done.gameID).name) was moved", comment: "Alert title after a move finished; the argument is the game's name")
    }

    private var next: GameMoveSuggestion? {
        guard !blocked, !accepting, failure == nil else { return nil }
        return model.presentableMoveSuggestion(excluding: postponed)
    }

    private var offerBinding: Binding<Bool> {
        Binding(get: { presented != nil }, set: { shown in
            guard !shown else { return }
            presented = nil
            // Wait for the closing transition before presenting the next offer.
            Task { @MainActor in presentNext() }
        })
    }

    private func presentNext() {
        guard presented == nil, let offer = next else { return }
        presented = offer
    }

    private var title: Text {
        guard let offer = presented else { return Text(verbatim: "") }
        return Text("Move \(RootView.game(offer.gameID).name) to the games folder?", comment: "Alert title; the argument is the game's name")
    }

    private func message(_ offer: GameMoveSuggestion) -> String {
        let name = RootView.game(offer.gameID).name
        let destination = (offer.destination.path as NSString).abbreviatingWithTildeInPath
        let risk = switch offer.host {
        case .crossOver:
            String(localized: "\(name) is inside a CrossOver bottle. Deleting the bottle in CrossOver would delete the game too.",
                comment: "Move offer after adopting a game; the argument is the game's name")
        case .whisky:
            String(localized: "\(name) is inside a Whisky bottle. Deleting the bottle in Whisky would delete the game too.",
                comment: "Move offer after adopting a game; the argument is the game's name")
        case .yaagl:
            String(localized: "\(name) is inside Yaagl's data folder. Removing Yaagl's data would delete the game too.",
                comment: "Move offer after adopting a game; the argument is the game's name")
        case .otherApp:
            String(localized: "\(name) is inside another app's data folder. If that app removes its data, the game goes with it.",
                comment: "Move offer after adopting a game; the argument is the game's name")
        }
        let move = String(localized: "MacGacha can move it to \(destination). The other app won't find the game there afterwards.",
            comment: "Move offer after adopting a game; the argument is a folder path")
        return risk + "\n\n" + move
    }

    private var failureTitle: Text {
        guard let failure else { return Text(verbatim: "") }
        return Text("\(RootView.game(failure.gameID).name) wasn't moved", comment: "Alert title; the argument is the game's name")
    }
}

/// Why an accepted move offer didn't start.
struct MoveSuggestionFailure: Equatable {
    let gameID: String
    let message: String

    init?(_ result: MoveSuggestionResult, gameID: String) {
        self.gameID = gameID
        switch result {
        case .started: return nil
        case .stale:
            message = String(localized: "The game's folder changed while this question was open, so nothing was moved.")
        case .playing:
            message = String(localized: "The game is running. Quit it, then use Move… in the game menu.")
        case .busy:
            message = String(localized: "MacGacha is busy with another task. Try again later with Move… in the game menu.")
        case .destinationExists:
            message = String(localized: "The games folder already has a folder with this name. Choose another place with Move… in the game menu.")
        case .unavailable:
            message = String(localized: "The game or the games folder isn't available right now. Try again later with Move… in the game menu.")
        }
    }
}
