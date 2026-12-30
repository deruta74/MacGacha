// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import LauncherCore
import SwiftUI

/// Why the last launch failed, what changed since the last good session, and a one-time retry with that setup.
struct LaunchDetailsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let game: LauncherGame
    @State private var loading = true
    @State private var saving = false
    @State private var saveFailure: String?
    @State private var savingRecording: RecordingItem?

    private var recent: RecentLaunch? { model.reportableLaunch(game.id) }

    private var failure: LaunchFailureInfo? {
        if case .failed(let failure) = model.launchState(for: game.id) { return failure }
        return nil
    }
    private var successful: SuccessfulLaunch? { failure?.diagnosis?.previous ?? model.successfulLaunches[game.id] }
    private var changes: [LaunchChangedValue] {
        guard let previous = successful?.configuration,
            let attempted = failure?.diagnosis?.attempted ?? recent?.configuration else { return [] }
        return model.launchChangedValues(previous: previous, attempted: attempted)
    }
    private var offersRetry: Bool { failure?.diagnosis?.retryID != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Launch Details").font(.title3.bold())
                    Text(verbatim: model.editionDisplayName(game)).foregroundStyle(.secondary)
                }
                Spacer()
                if let context = model.launchIssueContext(game.id) {
                    LaunchIssueButton(context: context).disabled(saving || loading)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let failure {
                        Label(LaunchDiagnosticText.explanation(failure), systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let recent { sessionCard(recent) }
                    if !changes.isEmpty { changedValues }
                    if let redirects = model.hostsFileRedirects(for: game.id) { hostsEntries(redirects) }
                    lastSuccessful
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 460)
            if let failure, failure.cause != .hostsFileRedirect {
                Text(offersRetry
                    ? String(localized: "Uses the previous installed configuration once, without changing saved settings.")
                    : String(localized: "Verify files or check Dependencies. Game updates cannot be undone here."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if failure?.hasLog == true, model.canOpenLaunchLog(game.id) { Button("Open Log") { model.openLaunchLog(game.id) } }
                // Only the recording of the session shown here, never an older one.
                if let recording = model.recordingOfShownLaunch(game.id) { Button("Save Recording…") { savingRecording = recording } }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(offersRetry ? .cancelAction : .defaultAction)
                if offersRetry {
                    Button("Try Previous Configuration Once") {
                        model.retrySuccessfulLaunch(game.id)
                        dismiss()
                    }
                    .disabled(!model.canRetrySuccessfulLaunch(game.id))
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 540)
        .frame(maxHeight: SettingsView.height(640))
        .task { await model.refreshLaunchHistory(); loading = false }
        .sheet(item: $savingRecording) { SaveRecordingSheet(recording: $0) }
    }

    private func sessionCard(_ recent: RecentLaunch) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                if let ended = recent.endedAt {
                    Text("Last session").font(.headline)
                    Text(ended, format: .dateTime.day().month().year().hour().minute())
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Current session").font(.headline)
                }
                Spacer()
                Menu {
                    ForEach(FreezeStage.allCases, id: \.self) { stage in
                        Button {
                            saveFreeze(stage, sessionID: recent.sessionID)
                        } label: {
                            if stage == recent.freezeStage {
                                Label(stage.label, systemImage: "checkmark")
                            } else {
                                Text(stage.label)
                            }
                        }
                    }
                } label: {
                    Label("Game froze", systemImage: "snowflake")
                }
                .fixedSize()
                .disabled(loading || saving)
            }
            if let stage = recent.freezeStage {
                Label(stage.label, systemImage: "snowflake").font(.callout.weight(.medium))
            } else {
                Text("If the game froze, choose when it happened. This session won’t count as a successful launch.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let saveFailure { Text(verbatim: saveFailure).foregroundStyle(.red).font(.callout) }
            if recent.sessionID != successful?.sessionID, successful == nil || changes.isEmpty {
                configuration(recent.configuration)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10, style: .continuous))
    }

    private func saveFreeze(_ stage: FreezeStage, sessionID: UUID) {
        guard !saving else { return }
        saving = true
        saveFailure = nil
        Task {
            defer { saving = false }
            do { try await model.markFreeze(game.id, sessionID: sessionID, stage: stage) }
            catch {
                saveFailure = launcherError(error).userMessage
                await model.refreshLaunchHistory()
            }
        }
    }

    /// Previous → attempted, one row per value that differs.
    private var changedValues: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Changed values").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text(verbatim: "").gridColumnAlignment(.trailing)
                    Text("Previous")
                    if recent?.endedAt != nil { Text("Last session") }
                    else if recent != nil { Text("Current session") }
                    else { Text("Attempted") }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(changes, id: \.field) { change in
                    GridRow {
                        Text(verbatim: change.label).foregroundStyle(.secondary)
                        Text(verbatim: change.previous)
                        Text(verbatim: change.attempted).fontWeight(.medium)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .textSelection(.enabled)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10, style: .continuous))
    }

    /// Read-only evidence from /etc/hosts. MacGacha never edits the file, so the user removes these lines.
    private func hostsEntries(_ redirects: HostsFileRedirects) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Entries in /etc/hosts", comment: "Section title. /etc/hosts is a file path, keep it unchanged").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                ForEach(redirects.entries, id: \.host) { entry in
                    GridRow {
                        Text(verbatim: entry.address).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text(verbatim: entry.host)
                    }
                }
            }
            .font(.callout.monospaced())
            .textSelection(.enabled)
            if redirects.totalCount > redirects.entries.count {
                Text("And \(redirects.totalCount - redirects.entries.count) more", comment: "Below a list of host names; the argument is how many are not shown")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Text("Another launcher may have added these entries. Remove these host names from /etc/hosts, for example with sudo nano /etc/hosts in Terminal, then start the game again. MacGacha never changes this file.",
                comment: "/etc/hosts and the Terminal command are literal text, keep them unchanged")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10, style: .continuous))
    }

    private var lastSuccessful: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Last successful launch").font(.headline)
                Spacer()
                if let successful {
                    Text(successful.endedAt, format: .dateTime.day().month().year().hour().minute())
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let successful {
                configuration(successful.configuration)
                Text("Recorded after a normal session of at least two minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if loading {
                ProgressView().controlSize(.small)
            } else {
                Text("No successful launch recorded for this edition.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func configuration(_ value: LaunchConfiguration) -> some View {
        let display = model.launchConfigurationDisplay(value)
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
            row("macOS", display.macOS)
            row("MacGacha", display.macGacha)
            row("Game build", display.gameBuild)
            row("Graphics", display.backend)
            row("Runtime", display.runtime)
            row("Components", display.components)
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension FreezeStage {
    var label: String {
        switch self {
        case .login: String(localized: "At login")
        case .worldLoading: String(localized: "While loading the world")
        case .playing: String(localized: "During gameplay")
        case .exit: String(localized: "On exit")
        }
    }
}
