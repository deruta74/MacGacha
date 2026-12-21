// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import Launch
import LauncherCore
import SwiftUI

struct LaunchIssueButton: View {
    var context: LaunchIssueContext?
    @State private var showing = false

    var body: some View {
        Button("Report a Bug…", systemImage: "ladybug") { showing = true }
            .help("Report a Bug…")
            .sheet(isPresented: $showing) { LaunchIssueSheet(context: context) }
            #if DEBUG
            .onAppear {
                let defaults = UserDefaults.standard
                if defaults.string(forKey: "MacGachaDebugGameState") != nil && defaults.bool(forKey: "MacGachaDebugIssuePreview") {
                    showing = true
                }
            }
            #endif
    }
}

struct LaunchIssueSheet: View {
    @Environment(\.dismiss) private var dismiss
    let context: LaunchIssueContext?
    @State private var draft: LaunchIssueDraft?
    @State private var copied = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Bug report").font(.title3.bold())
            Text("Opening the form sends these details to GitHub in the URL. Review the form and add your steps before submitting. Logs stay on your Mac.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let draft {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        fields(draft.fields)
                        if !draft.choices.isEmpty {
                            Divider()
                            Label("Choose these options on GitHub", systemImage: "chevron.up.chevron.down")
                                .font(.headline)
                            fields(draft.choices)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .textSelection(.enabled)
                }
                .scrollBounceBehavior(.basedOnSize)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let failure {
                Text(verbatim: failure).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let draft {
                    Button {
                        copied = Self.copy(draft, to: .general)
                        failure = copied ? nil : String(localized: "Couldn’t copy the report. Select the text and copy it manually.")
                    } label: {
                        if copied { Label("Copied", systemImage: "checkmark") }
                        else { Label("Copy for GitHub", systemImage: "doc.on.doc") }
                    }
                    if let url = draft.url {
                        Button("Open GitHub Form", systemImage: "arrow.up.right.square") {
                            // Launch Services may invoke SwiftUI's URL completion off the main actor.
                            if !NSWorkspace.shared.open(url) {
                                failure = String(localized: "Couldn’t open GitHub. You can still copy the report.")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 570, height: SettingsView.height(context == nil ? 330 : 560))
        .task {
            guard draft == nil, let info = try? await BlockingIO.run({ LaunchSystemInfo.current() }) else { return }
            draft = LaunchIssueDraft(system: info.system, legacy: info.legacy, context: context)
        }
    }

    private func fields(_ items: [LaunchIssueDraft.Field]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
            ForEach(items) { field in
                GridRow {
                    Text(verbatim: field.label)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                        .fixedSize(horizontal: true, vertical: true)
                    Text(verbatim: field.value).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.callout)
    }

    static func copy(_ draft: LaunchIssueDraft, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(draft.text, forType: .string)
    }
}
