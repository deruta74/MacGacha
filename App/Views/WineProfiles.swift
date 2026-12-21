// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Launch
import SwiftUI

struct WineProfilePicker: View {
    @Environment(AppModel.self) private var model
    let gameID: String
    @State private var renaming = false

    static var explanation: String {
        String(localized: "Each profile has separate Wine settings and game data within its Wine prefix. Some games may share a saved login across profiles.")
    }

    var body: some View {
        Picker("Wine Profile", selection: Binding(
            get: { model.launchSettings(for: gameID).profileSlot },
            set: { if let profile = AccountProfile(rawValue: $0) { model.selectProfile(profile, for: gameID) } }
        )) {
            let settings = model.launchSettings(for: gameID)
            if settings.accountProfile == nil {
                Text("Unsupported Profile").tag(settings.profileSlot).disabled(true)
            }
            ForEach(AccountProfile.allCases, id: \.self) { profile in
                Text(verbatim: model.profileLabel(gameID, profile)).tag(profile.rawValue)
            }
        }
        if let current = model.launchSettings(for: gameID).accountProfile {
            Button("Rename Profile…") { renaming = true }
                .sheet(isPresented: $renaming) { ProfileNameSheet(gameID: gameID, profile: current) }
        }
    }
}

struct WineProfileMenu: View {
    @Environment(AppModel.self) private var model
    let gameID: String
    @Binding var gameSheet: GameSheet?
    let compact: Bool

    private var selected: AccountProfile? { model.launchSettings(for: gameID).accountProfile }
    private var title: String {
        selected.map { model.profileLabel(gameID, $0) } ?? String(localized: "Unsupported Profile")
    }

    var body: some View {
        if compact {
            Menu {
                items
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack").accessibilityHidden(true)
                    Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .contentShape(.capsule)
                .launcherGlass(.interactive, in: .capsule)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 224, alignment: .trailing)
            .foregroundStyle(.white)
            .help(title)
            .accessibilityLabel(Text("Wine Profile"))
            .accessibilityValue(Text(verbatim: title))
        } else {
            Menu("Wine Profile") { items }
                .help(WineProfilePicker.explanation)
        }
    }

    @ViewBuilder private var items: some View {
        ForEach(AccountProfile.allCases, id: \.self) { profile in
            Toggle(isOn: Binding(get: { selected == profile }, set: {
                if $0 { model.selectProfile(profile, for: gameID) }
            })) { Text(verbatim: model.profileLabel(gameID, profile)) }
        }
        if let selected {
            Divider()
            Button("Rename Profile…", systemImage: "pencil") { gameSheet = .profileName(gameID, selected) }
            if model.canCreateShortcut(gameID) {
                Button("Create Shortcut for Profile \(selected.rawValue)", systemImage: "plus.app") {
                    Task {
                        do {
                            let url = try await model.createShortcut(gameID, profile: selected)
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } catch { model.show(error) }
                    }
                }
            }
        }
    }
}

struct ProfileNameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let gameID: String
    let profile: AccountProfile
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Profile \(profile.rawValue)").font(.headline)
            TextField("Profile name", text: $name)
                .focused($focused)
                .onChange(of: name) { _, value in name = String(value.prefix(32)) }
            Text("Leave the name blank to use the profile number.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Done") {
                    model.renameProfile(gameID, profile, name: name)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 380)
        .onAppear { name = model.profileName(gameID, profile); focused = true }
    }
}

struct ShortcutProfileChoice: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Choose a Wine Profile", isPresented: Binding(
                get: { model.profileChoiceGameID != nil },
                set: { if !$0 { model.profileChoiceGameID = nil } }
            ), presenting: model.profileChoiceGameID) { id in
                ForEach(AccountProfile.allCases, id: \.self) { profile in
                    Button(model.profileLabel(id, profile)) { model.selectProfile(profile, for: id) }
                }
            } message: { _ in
                Text("This shortcut needs a different Wine profile. Choose one, then press Play.")
            }
    }
}
