// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import LauncherCore
import SwiftUI

struct SettingsView: View {
    enum Tab: String, CaseIterable {
        case general, downloads, updates, games, privacy
    }

    @Environment(AppModel.self) private var model
    @AppStorage("settingsTab") private var tab = Tab.general

    /// Settings windows aren't resizable, so pick a height that leaves room for the menu bar and Dock.
    static func height(_ preferred: CGFloat) -> CGFloat {
        let visible = NSScreen.main?.visibleFrame.height ?? 800
        return max(300, min(preferred, visible - 120))
    }

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            DownloadSettings()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                .tag(Tab.downloads)
            UpdateSettings()
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
                .tag(Tab.updates)
            GameSettings()
                .tabItem { Label("Games", systemImage: "gamecontroller") }
                .tag(Tab.games)
            PrivacySettings()
                .tabItem { Label("Privacy", systemImage: "hand.raised") }
                .tag(Tab.privacy)
        }
        .task { await model.refreshNotificationAuthorization() }
        // Coming back from System Settings may have changed the permission.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshNotificationAuthorization() }
        }
    }
}

/// One tab: a grouped form at the shared width. Longer tabs scroll inside the height they get.
private struct SettingsPane<Content: View>: View {
    let height: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .frame(width: 560, height: SettingsView.height(height))
    }
}

private struct SettingsFooter: View {
    let text: String
    init(_ text: LocalizedStringResource) { self.text = String(localized: text) }
    init(verbatim text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var choosing = false
    @State private var language = InterfaceLanguageSettings()
    @AppStorage("animatedBackgrounds") private var animatedBackgrounds = true
    @AppStorage("animatedBackgroundsChosen") private var animatedChosen = false

    var body: some View {
        SettingsPane(height: 520) {
            Section {
                Picker("Language", selection: Binding(get: { language.selection }, set: { language.select($0) })) {
                    Text(InterfaceLanguageSettings.systemName).tag(InterfaceLanguage?.none)
                    Divider()
                    ForEach(InterfaceLanguage.allCases) { option in
                        Text(verbatim: option.endonym).tag(Optional(option))
                    }
                }
                if language.needsRestart {
                    LanguageRestartRow()
                }
            } footer: {
                SettingsFooter("System follows the language order in macOS. HoYoPlay's art and events follow the interface language where HoYoPlay offers it.")
            }
            .onAppear { language.reload() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in language.reload() }
            Section {
                Picker("Region", selection: Binding(get: { model.region }, set: { model.region = $0 })) {
                    Text("Global").tag(Region.global)
                    Text("Mainland China (Beta)").tag(Region.mainlandChina)
                }
            } footer: {
                SettingsFooter("Shows the games for this region's servers. A download or game in the other region keeps going when you switch. Mainland China is in beta: signing in hasn't been tested yet.")
            }
            Section {
                LabeledContent("Install games in") {
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(model.installRoot.path(percentEncoded: false))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                HStack {
                    Spacer()
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.installRoot])
                    }
                    Button("Choose…") { choosing = true }
                }
            } footer: {
                SettingsFooter("Games need a lot of space. Pick a drive with at least 100 GB free.")
            }
            Section {
                Toggle("Animated backgrounds", isOn: Binding(
                    get: { animatedBackgrounds },
                    set: { animatedBackgrounds = $0; animatedChosen = true }
                ))
            } footer: {
                SettingsFooter("Plays the game's animated art when HoYoPlay provides it. Still images use less power.")
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.setInstallRoot(url) }
        }
    }
}

private struct DownloadSettings: View {
    @Environment(AppModel.self) private var model
    /// Turning the limit back on offers the value it had before.
    @State private var lastSpeedLimit: Int64?

    var body: some View {
        SettingsPane(height: 720) {
            Section {
                Toggle("Limit download speed", isOn: Binding(
                    get: { model.downloadSpeedLimit != nil },
                    set: { on in
                        if !on { lastSpeedLimit = model.downloadSpeedLimit }
                        setSpeedLimit(on ? lastSpeedLimit ?? AppModel.defaultDownloadSpeedLimit : nil)
                    }
                ))
                if let limit = model.downloadSpeedLimit {
                    LabeledContent("Maximum speed") {
                        SpeedField(label: "Maximum speed", value: Double(limit) / 1_000_000) {
                            setSpeedLimit(AppModel.downloadSpeedLimit(megabytesPerSecond: $0))
                        }
                    }
                }
            } footer: {
                SettingsFooter("Limits game downloads, updates and pre-downloads, so other apps on your network stay fast. Changes apply to running downloads right away.")
            }
            Section {
                Toggle("Download while playing", isOn: Binding(
                    get: { model.downloadWhilePlaying },
                    set: { enabled in
                        do { try model.setDownloadWhilePlaying(enabled) } catch { model.show(error) }
                    }
                ))
                if model.downloadWhilePlaying {
                    LabeledContent("Maximum speed while playing") {
                        SpeedField(label: "Maximum speed while playing", value: Double(model.playingDownloadSpeedLimit) / 1_000_000) { value in
                            do { try model.setPlayingDownloadSpeedLimit(AppModel.downloadSpeedLimit(megabytesPerSecond: value)) }
                            catch { model.show(error) }
                        }
                    }
                }
            } footer: {
                SettingsFooter("Downloads pause before a game starts unless this is on. While playing, the lower of the two speed limits applies.")
            }
            UpdateQueueSettings()
        }
    }

    private func setSpeedLimit(_ bytesPerSecond: Int64?) {
        do { try model.setDownloadSpeedLimit(bytesPerSecond) } catch { model.show(error) }
    }
}

/// A megabytes-per-second field with its unit.
private struct SpeedField: View {
    let label: LocalizedStringKey
    let value: Double
    let commit: @MainActor @Sendable (Double) -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextField(label, value: Binding(get: { value }, set: { commit($0) }),
                      format: .number.precision(.fractionLength(0...1)))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 72)
            Text("MB/s", comment: "Unit after the download speed field: megabytes per second")
                .foregroundStyle(.secondary)
        }
    }
}

private struct UpdateSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsPane(height: 300) {
            Section {
                Toggle("Automatically check for updates", isOn: Binding(
                    get: { model.automaticallyChecksForUpdates },
                    set: { model.automaticallyChecksForUpdates = $0 }
                ))
                HStack {
                    Spacer()
                    Button("Check Now") { model.checkForUpdates() }
                        .disabled(!model.canCheckForUpdates)
                }
            } footer: {
                SettingsFooter("MacGacha asks before it downloads an update and waits until no game or download is running to install it.")
            }
            Section {
                Toggle("Update dependencies automatically", isOn: Binding(
                    get: { model.autoUpdateDependencies },
                    set: { model.autoUpdateDependencies = $0 }
                ))
            } footer: {
                SettingsFooter("MacGacha installs new recommended versions of Wine and other dependencies in the background. Versions you choose by hand stay as they are.")
            }
        }
    }
}

private struct GameSettings: View {
    @Environment(AppModel.self) private var model
    /// Turning the limit back on offers the value it had before.
    @State private var lastBatteryLimit = 60

    private func setBatteryLimit(_ limit: Int?) {
        do { try model.setBatteryFrameLimit(limit) } catch { model.show(error) }
    }

    var body: some View {
        SettingsPane(height: 460) {
            Section {
                Toggle("Game Mode for games", isOn: Binding(
                    get: { model.gameModeEnabled },
                    set: { model.gameModeEnabled = $0 }
                ))
            } footer: {
                SettingsFooter("macOS gives a full-screen game priority on the CPU and GPU and lowers latency for AirPods and controllers. Takes effect the next time you play.")
            }
            Section {
                Toggle("Lower frame rate on battery", isOn: Binding(
                    get: { model.batteryFrameLimit != nil },
                    set: { on in
                        if !on, let current = model.batteryFrameLimit { lastBatteryLimit = current }
                        setBatteryLimit(on ? lastBatteryLimit : nil)
                    }
                ))
                if let limit = model.batteryFrameLimit {
                    Picker("Frame limit on battery", selection: Binding(get: { limit }, set: { setBatteryLimit($0) })) {
                        ForEach([30, 60], id: \.self) { fps in
                            Text(fps.formatted()).tag(fps)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            } footer: {
                SettingsFooter("Applies when a game starts on battery power. Works for Honkai: Star Rail and turns off the Genshin Impact frame-rate unlock. Other games keep their own limit.")
            }
            Section {
                Toggle("Notifications", isOn: Binding(
                    get: { model.notificationsEnabled },
                    set: { model.notificationsEnabled = $0 }
                ))
                if model.notificationsEnabled, model.notificationAuthorization == .denied {
                    LabeledContent {
                        Button("Open System Settings") { model.openNotificationSettings() }
                    } label: {
                        Text("Notifications are turned off for MacGacha in System Settings.")
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                SettingsFooter("Tells you when a download or update finishes or needs attention, and when a new game version or pre-download appears. Only while MacGacha is in the background.")
            }
        }
    }
}

private struct PrivacySettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsPane(height: 340) {
            Section {
                Toggle("Wish history export", isOn: Binding(
                    get: { model.wishHistoryEnabled },
                    set: { model.wishHistoryEnabled = $0 }
                ))
            } footer: {
                if model.wishHistoryEnabled {
                    SettingsFooter(verbatim: model.wishHistoryExplanation)
                } else {
                    SettingsFooter("Adds Export Wish History… to each game's menu. While off, MacGacha doesn't read the history link or contact HoYoverse for it.")
                }
            }
            Section {
                Toggle("Save session logs", isOn: Binding(
                    get: { model.sessionLogsEnabled },
                    set: { model.sessionLogsEnabled = $0 }
                ))
            } footer: {
                SettingsFooter("Logs of what the game and Wine print while you play. They stay on this Mac and help with bug reports. When off, MacGacha keeps only what it needs to put game files back.")
            }
        }
    }
}

/// Offers the restart that applies a new interface language, or says what it waits for.
private struct LanguageRestartRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Restart MacGacha to use the new language.")
                if model.languageRestart != nil {
                    Text("Getting ready to restart…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let blocker = model.languageRestartBlocker {
                    Text(blocker.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if model.languageRestart != nil {
                ProgressView().controlSize(.small)
            } else {
                Button("Restart Now") { Task { await model.restartForLanguage() } }
                    .disabled(model.languageRestartBlocker != nil)
            }
        }
    }
}

#Preview {
    SettingsView()
        .environment(AppModel.preview())
}
