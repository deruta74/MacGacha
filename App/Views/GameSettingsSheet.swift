// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import LauncherCore
import RuntimeManager
import SwiftUI

/// How one game launches. Every change is saved at once and applies the next time Play is pressed.
struct GameSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let game: LauncherGame

    @State private var showsFpsRisk = false
    @State private var customFpsTarget = false
    @State private var preparingReset = false
    @State private var resetPreview: WinePrefixResetPreview?
    @State private var confirmingPrefixReset = false
    @State private var confirmingGameDataCopy = false
    @State private var gameDataCopyResult: String?
    private struct CopyCheck: Equatable {
        let game: String
        let slot: Int
        let resetting: String?
    }

    private var copyCheck: CopyCheck {
        CopyCheck(game: game.id, slot: settings.wrappedValue.profileSlot, resetting: model.prefixResetGame)
    }

    @State private var eligibleCopy: CopyCheck?
    private var hasOlderGameDataPrefix: Bool { eligibleCopy == copyCheck }
    @State private var page = Page.graphics

    /// The sheet shows one page at a time. Audio appears only for games with a sound option,
    /// Debug only in Debug mode.
    enum Page: String, Hashable { case graphics, display, audio, advanced, debug }

    private var pages: [Page] {
        [.graphics, .display] + (model.offersSurround(for: game.id) ? [.audio] : []) + [.advanced]
            + (model.debugMode.enabled ? [.debug] : [])
    }

    private var settings: Binding<LaunchSettings> {
        Binding(
            get: { model.launchSettings(for: game.id) },
            set: { newValue in
                do { try model.saveLaunchSettings(newValue, for: game.id) } catch { model.show(error) }
            }
        )
    }

    /// With one display there is nothing to choose, unless a choice was saved while another was connected.
    private var offersDisplayChoice: Bool {
        model.connectedDisplays.count > 1 || settings.wrappedValue.display != nil
    }

    private var missingDisplay: DisplayChoice? {
        guard let chosen = settings.wrappedValue.display,
            !model.connectedDisplays.contains(where: { $0.id == chosen.id }) else { return nil }
        return chosen
    }

    /// Selects by ID so a display that reports a new name still matches the saved choice.
    private var displayID: Binding<String?> {
        Binding(
            get: { settings.wrappedValue.display?.id },
            set: { id in
                var value = settings.wrappedValue
                if let id {
                    let name = model.connectedDisplays.first { $0.id == id }?.name ?? value.display?.name ?? ""
                    value.display = DisplayChoice(id: id, name: name)
                } else {
                    value.display = nil
                }
                settings.wrappedValue = value
            }
        )
    }

    private var displayFooter: String {
        if missingDisplay != nil {
            return String(localized: "That display isn't connected, so the game opens on the main display. Changes apply the next time you press Play.")
        }
        return String(localized: "The main display is the one with the menu bar. Changes apply the next time you press Play.")
    }

    private static func name(of display: String) -> String {
        display.isEmpty ? String(localized: "Unnamed Display") : display
    }

    /// Star Rail stores its frame rate in its own settings, which accept 30, 60 or 120.
    private var offersStarRailUnlock: Bool { LaunchResolver.offersStarRailUnlock(game.id) }

    /// Turning the unlock on lifts a lower frame limit, so the unlock isn't silently capped.
    private var unlockFPS: Binding<Bool> {
        Binding(
            get: { settings.wrappedValue.unlockFPS },
            set: { isOn in
                var value = settings.wrappedValue
                value.unlockFPS = isOn
                if isOn, let limit = value.frameLimit, limit < value.unlockTarget { value.frameLimit = value.unlockTarget }
                settings.wrappedValue = value
            }
        )
    }

    /// The first time it's turned on, the risk warning has to be confirmed before the switch moves.
    private var genshinFpsUnlock: Binding<Bool> {
        Binding(
            get: { model.genshinFpsUnlock(for: game.id) },
            set: { isOn in
                if isOn, !model.genshinFpsRiskAcknowledged {
                    showsFpsRisk = true
                    return
                }
                do { try model.setGenshinFpsUnlock(isOn, for: game.id) } catch { model.show(error) }
            }
        )
    }

    private var genshinFpsTarget: Binding<Int> {
        Binding(
            get: { model.genshinFpsTarget(for: game.id) },
            set: { target in
                do { try model.setGenshinFpsTarget(target, for: game.id) } catch { model.show(error) }
            }
        )
    }

    private var genshinFpsCustom: Binding<Bool> {
        Binding(
            get: { customFpsTarget },
            set: { custom in
                customFpsTarget = custom
                if !custom { genshinFpsTarget.wrappedValue = 120 }
            }
        )
    }

    /// Only Zenless Zone Zero has a DirectX 12 renderer, and only D3DMetal runs it.
    private var offersDirectX12: Bool { Recipes.recipe(for: game.id)?.supportsDirectX12 == true }

    /// Follows the launcher window as it is resized.
    var maxHeight: CGFloat = .infinity

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    pageTabs(compact: false)
                    pageTabs(compact: true)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 4)
                Form {
                    switch page {
                    case .graphics:
                        Section {
                            Picker("Graphics", selection: settings.backend) {
                                Text("D3DMetal", comment: "Graphics backend name; usually not translated").tag(RuntimeBackend.d3dmetal)
                                Text("DXMT", comment: "Graphics backend name; usually not translated").tag(RuntimeBackend.dxmt)
                            }
                            .pickerStyle(.segmented)
                            Picker("Frame limit", selection: settings.frameLimit) {
                                Text("Off").tag(Int?.none)
                                ForEach([30, 60, 90, 120], id: \.self) { fps in
                                    Text(fps.formatted()).tag(Int?.some(fps))
                                }
                            }
                            .pickerStyle(.segmented)
                            if offersDirectX12 {
                                Toggle("DirectX 12", isOn: settings.directX12)
                                    .disabled(settings.wrappedValue.backend != .d3dmetal)
                            }
                        } footer: {
                            Text(graphicsFooter)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if offersStarRailUnlock {
                            Section {
                                Toggle("Unlock 120 FPS", isOn: unlockFPS)
                            } footer: {
                                Text(unlockFooter)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if model.offersGenshinFps(for: game.id) {
                            Section {
                                Toggle("Unlock frame rate", isOn: genshinFpsUnlock)
                                if genshinFpsUnlock.wrappedValue {
                                    Picker("Target", selection: genshinFpsCustom) {
                                        Text(120.formatted()).tag(false)
                                        Text("Custom").tag(true)
                                    }
                                    .pickerStyle(.segmented)
                                    if customFpsTarget {
                                        TextField("Frames per second", value: genshinFpsTarget, format: .number,
                                            prompt: Text(verbatim: "61–360"))
                                    }
                                }
                            } footer: {
                                genshinFpsFooter
                            }
                        }
                    case .display:
                        if offersDisplayChoice {
                            Section {
                                Picker("Display", selection: displayID) {
                                    Text("Main Display").tag(String?.none)
                                    ForEach(model.connectedDisplays, id: \.id) { display in
                                        Text(Self.name(of: display.name)).tag(String?.some(display.id))
                                    }
                                    if let missing = missingDisplay {
                                        Text("\(Self.name(of: missing.name)) (Not Connected)",
                                            comment: "A chosen display that is unplugged; the argument is its name")
                                            .tag(String?.some(missing.id))
                                    }
                                }
                            } footer: {
                                Text(displayFooter)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Section {
                            Toggle("Retina resolution", isOn: settings.retina)
                        } footer: {
                            Text("Sharper, but much heavier on the GPU.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Section {
                            Toggle("Metal HUD", isOn: settings.metalHUD)
                            if settings.wrappedValue.metalHUD {
                                Picker("Contents", selection: settings.metalHUDContents) {
                                    ForEach(MetalHUDContents.allCases, id: \.self) { Text(MetalHUDDisplayName.name(of: $0)).tag($0) }
                                }
                                if settings.wrappedValue.metalHUDContents == .custom {
                                    ForEach(MetalHUDElement.allCases, id: \.self) { element in
                                        Toggle(MetalHUDDisplayName.name(of: element), isOn: hudElement(element))
                                            .padding(.leading, 12)
                                    }
                                }
                                Picker("Position", selection: settings.metalHUDPosition) {
                                    ForEach(MetalHUDPosition.allCases, id: \.self) { Text(MetalHUDDisplayName.name(of: $0)).tag($0) }
                                }
                                Picker("Size", selection: settings.metalHUDSize) {
                                    ForEach(MetalHUDSize.allCases, id: \.self) { Text(MetalHUDDisplayName.name(of: $0)).tag($0) }
                                }
                                .pickerStyle(.segmented)
                            }
                        } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Shows the frame rate, frame time and GPU load over the game from the next launch.")
                                // The shortcut belongs to D3DMetal's own HUD menu, so DXMT only gets the switch.
                                if settings.wrappedValue.backend == .d3dmetal {
                                    Text("In the game, Shift-F9 hides or shows it. If F9 controls media on your keyboard, add Fn.")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    case .audio:
                        Section {
                            Toggle("Surround sound", isOn: settings.surroundSound)
                            if offersSystemSpatial {
                                Toggle("Use macOS Spatial Audio", isOn: settings.surroundSystemSpatial)
                            }
                        } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Select surround sound in the game too. Supported headphones can play spatial audio. A 5.1 or 7.1 output receives the channels directly.")
                                if offersSystemSpatial {
                                    Text("Head tracking requires compatible headphones and must be enabled in Control Center. If macOS Spatial Audio fails, the game switches back to regular surround sound.")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        if offersSystemSpatial, settings.wrappedValue.surroundSystemSpatial {
                            Section {
                                Toggle("Lower latency (beta)", isOn: settings.surroundLowLatency)
                                if settings.wrappedValue.surroundLowLatency {
                                    SurroundLeadControl(title: "While playing", value: settings.surroundFocusedLeadMs,
                                        range: AppModel.surroundFocusedLeadRange,
                                        automatic: "Automatic: \(SurroundLeadControl.formatted(150)) in full screen with Game Mode on", defaultValue: 150)
                                    SurroundLeadControl(title: "In the background", value: settings.surroundUnfocusedLeadMs,
                                        range: AppModel.surroundUnfocusedLeadRange,
                                        automatic: "Automatic: the headphones' own delay plus 50 ms", defaultValue: 210)
                                }
                            } footer: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("In full screen with Game Mode on, MacGacha keeps less sound queued, because Game Mode shortens the AirPods delay. A value you set yourself also applies in a window. If the sound crackles or stops, raise it.")
                                    if settings.wrappedValue.surroundLowLatency {
                                        Link("Values differ between headphones. Tell us what works for yours",
                                            destination: SurroundLeadControl.reportURL)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                    case .advanced:
                        Section {
                            WineProfilePicker(gameID: game.id)
                        } footer: {
                            Text(WineProfilePicker.explanation).font(.caption).foregroundStyle(.secondary)
                        }
                        Section {
                            Toggle("Compatibility patches", isOn: settings.compatibilityPatches)
                        } footer: {
                            Text(patchesFooter)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Section {
                            LabeledContent {
                                if model.prefixResetGame == game.id || preparingReset {
                                    ProgressView().controlSize(.small)
                                } else {
                                    VStack(alignment: .trailing) {
                                        Button(model.gameDataCopyTitle) { confirmingGameDataCopy = true }
                                            .disabled(!hasOlderGameDataPrefix)
                                            .help(hasOlderGameDataPrefix ? "" : model.gameDataCopyNoOlderPrefix)
                                        Button(model.prefixResetTitle, role: .destructive) { preparingReset = true }
                                    }
                                    .disabled(model.prefixResetBlocker(for: game.id) != nil)
                                }
                            } label: {
                                Text("Wine prefix")
                            }
                        } footer: {
                            Text(model.prefixResetBlocker(for: game.id)?.reason
                                ?? String(localized: "If the game stopped starting after a change, a fresh prefix often helps."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    case .debug:
                        LaunchOptionsPage(game: game)
                    }
                }
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .onAppear {
                customFpsTarget = model.genshinFpsTarget(for: game.id) != 120
                #if DEBUG
                if let name = UserDefaults.standard.string(forKey: "MacGachaDebugSettingsPage").flatMap(Page.init(rawValue:)) { page = name }
                #endif
            }
            // Debug mode can be turned off in the Settings window while this page is open.
            .onChange(of: model.debugMode.enabled) { _, on in if !on, page == .debug { page = .graphics } }
            // A reset removes prefixes, so the check repeats when a reservation ends.
            .task(id: copyCheck) {
                let check = copyCheck
                eligibleCopy = nil
                guard check.resetting == nil, await model.hasOlderGameDataPrefix(check.game),
                    !Task.isCancelled, check == copyCheck else { return }
                eligibleCopy = check
            }
            .task(id: preparingReset) {
                guard preparingReset else { return }
                defer { preparingReset = false }
                do {
                    let preview = try await model.winePrefixResetPreview(game.id)
                    try Task.checkCancellation()
                    resetPreview = preview
                    confirmingPrefixReset = true
                } catch { if launcherError(error) != .cancelled { model.show(error) } }
            }
            .confirmationDialog(model.prefixResetTitle, isPresented: $confirmingPrefixReset, presenting: resetPreview) { preview in
                Button("Reset", role: .destructive) {
                    Task {
                        do { try await model.resetWinePrefix(game.id, preview: preview) }
                        catch { if launcherError(error) != .cancelled { model.show(error) } }
                    }
                }
            } message: { preview in
                if preview.profileSlots.isEmpty {
                    Text(model.prefixResetConfirmation)
                } else {
                    let slots = preview.profileSlots.formatted(.list(type: .and))
                    Text("\(model.prefixResetConfirmation)\n\nAffected profiles — \(slots) · \(ByteSize.text(preview.allocatedBytes))")
                }
            }
            .confirmationDialog(model.gameDataCopyTitle, isPresented: $confirmingGameDataCopy) {
                Button(model.gameDataCopyConfirmButton) {
                    Task {
                        do {
                            let found = try await model.requestGameDataCopy(game.id)
                            gameDataCopyResult = found ? model.gameDataCopyRequested : model.gameDataCopyNoOlderPrefix
                        } catch {
                            if launcherError(error) != .cancelled { model.show(error) }
                        }
                    }
                }
            } message: {
                Text(model.gameDataCopyConfirmation)
            }
            .alert(
                gameDataCopyResult ?? "",
                isPresented: Binding(
                    get: { gameDataCopyResult != nil },
                    set: { if !$0 { gameDataCopyResult = nil } }
                )
            ) {
                Button("OK") {}
            }
            .sheet(isPresented: $showsFpsRisk) {
                FpsRiskSheet(gameName: game.name) {
                    model.acknowledgeGenshinFpsRisk()
                    do { try model.setGenshinFpsUnlock(true, for: game.id) } catch { model.show(error) }
                }
            }
            // The tabs sit at the top like Dependencies, and the art behind the sheet names the game.
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // One size for every page, like Dependencies, so switching pages doesn't resize the
        // sheet. It stays within the height the launcher window leaves it, and longer pages scroll.
        .frame(width: 600, height: min(560, maxHeight))
    }

    private func pageTabs(compact: Bool) -> some View {
        MaintenanceTabs(selection: $page, items: pages, compact: compact) { page in
            Label { Text(Self.title(of: page)) } icon: { Image(systemName: Self.symbol(of: page)) }
        }
    }

    private static func symbol(of page: Page) -> String {
        switch page {
        case .graphics: "cube.transparent"
        case .display: "display"
        case .audio: "speaker.wave.2"
        case .advanced: "gearshape.2"
        case .debug: "ladybug"
        }
    }

    private static func title(of page: Page) -> String {
        switch page {
        case .graphics: String(localized: "Graphics", comment: "Game settings page")
        case .display: String(localized: "Display", comment: "Game settings page")
        case .audio: String(localized: "Audio", comment: "Game settings page")
        case .advanced: String(localized: "Advanced", comment: "Game settings page")
        case .debug: String(localized: "Debug", comment: "Game settings page")
        }
    }

    private var graphicsFooter: String {
        var text = String(localized: "The frame limit is set in the graphics layer, not in the game. Changes apply the next time you press Play.")
        if let mismatch = frameLimitMismatch {
            let hz = mismatch.refreshHz.formatted(.number.precision(.fractionLength(0...1)))
            text = String(localized: "This display runs at \(hz) Hz, which \(mismatch.limit) FPS doesn't divide evenly, so the graphics layer would hold frames longer and the game would run slower. MacGacha leaves the limit to the game on this display. Changes apply the next time you press Play.",
                comment: "First argument is the display refresh rate, second is the frame limit")
        }
        if offersDirectX12, settings.wrappedValue.backend != .d3dmetal {
            text = String(localized: "DirectX 12 needs D3DMetal. \(text)", comment: "The argument is the general note about graphics settings")
        }
        return text
    }

    /// The saved display (or the main one) and a frame limit that wouldn't divide its refresh rate.
    private var frameLimitMismatch: (limit: Int, refreshHz: Double)? {
        let value = settings.wrappedValue
        guard let limit = value.frameLimit,
            let selected = ConnectedDisplay.selection(in: model.connectedDisplays, for: value.display),
            let refresh = model.connectedDisplays[selected.index].refreshHz,
            !FrameLimitPolicy.backendCapApplies(limit: limit, refreshHz: refresh) else { return nil }
        return (limit, refresh)
    }

    private var unlockFooter: String {
        let value = settings.wrappedValue
        if value.unlockFPS, let limit = value.frameLimit, limit < value.unlockTarget, frameLimitMismatch == nil {
            return String(localized: "The frame limit is \(limit) FPS, so the game won't go above it. Set the limit to 120 or Off to play at 120 FPS.",
                comment: "The argument is the current frame limit")
        }
        return String(localized: "Sets 120 FPS in the game's own graphics settings before each launch. While it's on, the game hides its FPS option. Turning it off sets the game back to 60 FPS.")
    }

    private var genshinFpsFooter: some View {
        let value = settings.wrappedValue
        let on = genshinFpsUnlock.wrappedValue
        return VStack(alignment: .leading, spacing: 4) {
            if on, let limit = value.frameLimit, limit < value.unlockTarget, frameLimitMismatch == nil {
                Text("The frame limit is \(limit) FPS, so the game won't go above it. Raise the limit or set it to Off.",
                    comment: "The argument is the current frame limit")
            }
            if on, value.unlockTarget > 120 {
                Text("Above 120 FPS, recent game versions have disconnected players with error 10310-4001.")
            }
            Text("Loads a small helper into the game that raises its 60 FPS limit. HoYoverse may treat it as a third-party tool, so use it at your own risk.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// Custom contents keep at least one element, so the last one can't be switched off.
    private func hudElement(_ element: MetalHUDElement) -> Binding<Bool> {
        Binding(
            get: { settings.wrappedValue.metalHUDElements.contains(element) },
            set: { on in
                var value = settings.wrappedValue
                if on { if !value.metalHUDElements.contains(element) { value.metalHUDElements.append(element) } }
                else {
                    guard value.metalHUDElements.count > 1 else { return }
                    value.metalHUDElements.removeAll { $0 == element }
                }
                settings.wrappedValue = value
            }
        )
    }

    /// The system path needs Surround on and a Surround revision that has it.
    private var offersSystemSpatial: Bool {
        settings.wrappedValue.surroundSound && model.offersSurroundSystemSpatial(for: game.id)
    }

    private var patchesFooter: String {
        String(localized: """
            Workarounds \(game.name) needs to start on a Mac, such as a small helper that starts the game. \
            They don't change the game's files. With patches off, the game usually doesn't start.
            """, comment: "The argument is the game's name")
    }
}

/// A queued-audio delay in milliseconds: a slider for rough changes and a field for exact ones.
/// Nil means the module's own value; with `automatic` set, the switch returns to it.
private struct SurroundLeadControl: View {
    static let reportURL = URL(string: "https://github.com/deruta74/MacGacha/issues/new?template=surround-latency.yml")!
    // Unit symbols come from the system, so "ms" follows the interface language.
    // MeasurementFormatter's unit names read "msec" or "millisecs" in English, so take the
    // abbreviation the number formatter itself uses ("0 ms", "0 мс") and drop the number.
    private static let unit: String = Measurement(value: 0, unit: UnitDuration.milliseconds)
        .formatted(.measurement(width: .abbreviated))
        .replacingOccurrences(of: 0.formatted(), with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)

    static func formatted(_ milliseconds: Int) -> String {
        Measurement(value: Double(milliseconds), unit: UnitDuration.milliseconds).formatted(.measurement(width: .abbreviated))
    }

    let title: LocalizedStringResource
    @Binding var value: Int?
    let range: ClosedRange<Int>
    let automatic: LocalizedStringResource
    let defaultValue: Int

    var body: some View {
        Toggle(isOn: Binding(get: { value == nil }, set: { value = $0 ? nil : defaultValue })) {
            Text(title)
            Text(automatic)
        }
        .accessibilityLabel(Text(verbatim: String(localized: title) + ", " + String(localized: automatic)))
        if value != nil { editor }
    }

    private var editor: some View {
        HStack(spacing: 8) {
            // Snaps to 10 ms without tick marks, which crowd a range this wide.
            Slider(value: Binding(get: { Double(current) }, set: { value = Int(($0 / 10).rounded()) * 10 }),
                in: Double(range.lowerBound)...Double(range.upperBound))
                .frame(minWidth: 140)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(verbatim: Self.formatted(current)))
            TextField(String(localized: title), value: Binding(get: { current }, set: { value = min(max($0, range.lowerBound), range.upperBound) }),
                format: .number)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
            Text(verbatim: Self.unit).foregroundStyle(.secondary)
        }
    }

    private var current: Int { value ?? defaultValue }
}

#Preview {
    GameSettingsSheet(game: LauncherGame.all[2])
        .environment(AppModel.preview())
}
