// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import LauncherCore
import SwiftUI

/// Settings for Debug mode: what each launch records, and the recordings it left behind.
struct DebugModeSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var channels = ""
    @FocusState private var editingChannels: Bool

    private static let channelExample = "+relay,warn+d3d"

    private var settings: DebugModeSettings { model.debugMode }

    var body: some View {
        Section {
            Toggle("Debug mode", isOn: binding(\.enabled))
            if settings.enabled {
                Picker(selection: binding(\.profile)) {
                    ForEach(DebugModeSettings.Profile.allCases, id: \.self) { profile in
                        Text(verbatim: profile.title).tag(profile)
                    }
                } label: {
                    Text("Record", comment: "Verb: what a Debug mode recording covers")
                    Text(verbatim: settings.profile.explanation)
                }
                if settings.profile == .custom { customChoices }
            }
            if let overview = model.recordingsOverview, settings.enabled || overview.count > 0 {
                LabeledContent("Recordings") {
                    HStack(spacing: 10) {
                        Text(verbatim: overview.count == 0 ? "—" : "\(overview.count.formatted()) · \(ByteSize.text(overview.bytes))")
                            .monospacedDigit()
                        Button("Show in Finder") { model.showRecordings() }
                    }
                }
            }
        } footer: {
            Text("Records detailed logs of every launch, to find out why a game crashed, froze or slowed down. Games can run slower. Recordings stay on this Mac until you share them. Changes apply the next time you press Play.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .animation(.smooth(duration: 0.2), value: settings)
        .task { await model.refreshRecordings() }
        .onAppear { channels = settings.extraChannels }
        // The saved settings can arrive after this page opened. Text being typed stays.
        .onChange(of: settings.extraChannels) { _, saved in if !editingChannels { channels = saved } }
    }

    @ViewBuilder private var customChoices: some View {
        ForEach(DebugModeSettings.Topic.allCases, id: \.self) { topic in
            Toggle(isOn: Binding(
                get: { settings.topics.contains(topic) },
                set: { on in
                    if on { model.debugMode.topics.insert(topic) } else { model.debugMode.topics.remove(topic) }
                }
            )) { Text(verbatim: topic.title) }
            .padding(.leading, 12)
        }
        VStack(alignment: .leading, spacing: 6) {
            TextField("Extra Wine channels", text: $channels, prompt: Text(verbatim: Self.channelExample))
                .autocorrectionDisabled()
                .focused($editingChannels)
                // Saved while typing, because Play in the launcher window doesn't end editing here.
                .onChange(of: channels) { saveChannels() }
            if !DebugModeSettings.validChannels(trimmedChannels) {
                note("Separate Wine channels with commas and no spaces, for example +relay,warn+d3d.", symbol: "xmark.octagon.fill")
            } else if tracesEveryCall {
                note("Recording every call can make the game unplayable, and its anti-cheat may react to the slowdown.",
                    symbol: "exclamationmark.triangle.fill")
            }
        }
        .padding(.leading, 12)
    }

    private func note(_ text: LocalizedStringKey, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .symbolRenderingMode(.multicolor)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var trimmedChannels: String { channels.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// relay and snoop print a line for every Windows call the game makes, and all includes both.
    /// Other message classes such as err+all are harmless.
    private var tracesEveryCall: Bool {
        trimmedChannels.lowercased().split(separator: ",").contains { item in
            ["relay", "snoop", "all"].contains { item.hasSuffix($0) && ["", "+", "trace+"].contains(String(item.dropLast($0.count))) }
        }
    }

    /// Invalid text stays in the field with its explanation, and the last valid value stays saved.
    private func saveChannels() {
        guard DebugModeSettings.validChannels(trimmedChannels), trimmedChannels != settings.extraChannels else { return }
        model.debugMode.extraChannels = trimmedChannels
    }

    private func binding<Value>(_ key: WritableKeyPath<DebugModeSettings, Value>) -> Binding<Value> {
        Binding(get: { model.debugMode[keyPath: key] }, set: { model.debugMode[keyPath: key] = $0 })
    }
}

extension DebugModeSettings.Profile {
    var title: String {
        switch self {
        case .standard: String(localized: "Standard")
        case .graphics: String(localized: "Graphics")
        case .sound: String(localized: "Sound", comment: "What a Debug mode recording covers")
        case .login: String(localized: "Launch and Sign-in", comment: "What a Debug mode recording covers")
        case .network: String(localized: "Network", comment: "What a Debug mode recording covers")
        case .custom: String(localized: "Custom")
        }
    }

    var explanation: String {
        switch self {
        case .standard: String(localized: "Crashes, errors and loaded libraries. Start here.", comment: "Explains a Debug mode recording profile")
        case .graphics: String(localized: "Adds graphics messages and shows the Metal HUD, which measures frame rate and memory.", comment: "Explains a Debug mode recording profile")
        case .sound: String(localized: "Adds everything the game asks of the audio system.", comment: "Explains a Debug mode recording profile")
        case .login: String(localized: "Adds Windows services and web requests, for games that don't start or don't sign in.", comment: "Explains a Debug mode recording profile")
        case .network: String(localized: "Adds connections. These logs can hold more private details than the others.", comment: "Explains a Debug mode recording profile")
        case .custom: String(localized: "Records what you choose below.", comment: "Explains a Debug mode recording profile")
        }
    }
}

extension DebugModeSettings.Topic {
    var title: String {
        switch self {
        case .errors: String(localized: "Errors and crashes", comment: "Debug mode checklist")
        case .libraries: String(localized: "Loaded libraries", comment: "Debug mode checklist")
        case .processes: String(localized: "Processes", comment: "Debug mode checklist")
        case .graphics: String(localized: "Graphics")
        case .metalHUD: String(localized: "Metal HUD")
        case .sound: String(localized: "Sound", comment: "What a Debug mode recording covers")
        case .input: String(localized: "Keyboard, mouse and controllers", comment: "Debug mode checklist")
        case .network: String(localized: "Network", comment: "What a Debug mode recording covers")
        case .services: String(localized: "Sign-in and services", comment: "Debug mode checklist")
        case .systemLog: String(localized: "macOS log", comment: "Debug mode checklist")
        }
    }
}
