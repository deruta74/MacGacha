// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import LauncherCore
import SwiftUI

/// Above Play in Debug mode. While a game is recorded: what is recorded, and a way to capture a frozen game,
/// which can't show anything itself. Otherwise a reminder that launches are recorded, with the newest recording.
struct RecordingCapsule: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let gameID: String
    /// The game is installed and nothing is running or starting.
    let isIdle: Bool
    let saveRecording: (RecordingItem) -> Void

    var body: some View {
        // A capture's result outlives the recording when the game closes during it.
        if let text = status {
            capsule {
                indicator
                Text(verbatim: text)
                    .contentTransition(.opacity)
                // The result of the last capture stays readable for a moment before another is offered.
                if model.freezeCaptureState(for: gameID) == nil, model.canCaptureFreeze(gameID) {
                    link("Capture a Freeze") { model.startFreezeCapture(gameID) }
                        .help("Records what the frozen game is doing. It takes a few seconds and doesn't close the game.")
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: model.freezeCaptureState(for: gameID))
            .onChange(of: model.freezeCaptureState(for: gameID)) { _, state in
                if state != nil, let status { AccessibilityNotification.Announcement(status).post() }
            }
        } else if isIdle, model.debugMode.enabled {
            capsule {
                Image(systemName: "ladybug").accessibilityHidden(true)
                // Changed options can explain a difference in how the game runs, so they are named first.
                if model.hasChangedLaunchOptions(gameID) { Text("Changed launch options") } else { Text("Debug mode is on") }
                if let recording = model.savableRecording(for: gameID) { link("Save Recording…") { saveRecording(recording) } }
            }
        }
    }

    private func capsule(@ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 8) { content() }
            .font(.callout)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 30)
            .launcherGlass(in: .capsule)
            .transition(.opacity)
    }

    private func link(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.link)
            .underline()
            .fixedSize()
    }

    @ViewBuilder private var indicator: some View {
        switch model.freezeCaptureState(for: gameID) {
        case .capturing: ProgressView().controlSize(.small).environment(\.colorScheme, .dark)
        case .captured: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        case nil: Image(systemName: "record.circle").foregroundStyle(.red).accessibilityHidden(true)
        }
    }

    private var status: String? {
        switch model.freezeCaptureState(for: gameID) {
        case .capturing: String(localized: "Capturing the freeze…")
        case .captured: String(localized: "Freeze captured")
        case .failed: String(localized: "The freeze couldn't be captured")
        case nil:
            model.activeRecording(for: gameID).map { profile in
                model.recordingReduced(for: gameID)
                    ? String(localized: "Recording less because the disk is almost full")
                    : String(localized: "Recording · \(profile.title)", comment: "Shown while a game is recorded in Debug mode. The argument is what is recorded, e.g. Graphics")
            }
        }
    }
}

/// Builds the redacted copy of one recording and saves it where the user chooses.
struct SaveRecordingSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recording: RecordingItem

    @State private var archive: DiagnosticZip?
    @State private var failure: String?
    @State private var saved = false
    @State private var saveFailed = false
    @State private var choosingDestination = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Save Recording").font(.title3.bold())
                // The date tells sessions of the same game apart.
                Text(verbatim: [gameName, recording.startedAt.formatted(date: .abbreviated, time: .shortened)].joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }
            status
                .fixedSize(horizontal: false, vertical: true)
            Text("Account IDs, sign-in tokens, email and network addresses and your user name are removed from this copy. MacGacha finds them by pattern and can miss some, so look through the files before you share them.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                if saved || failure != nil {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Save…") { choosingDestination = true }
                        .keyboardShortcut(.defaultAction)
                        .disabled(archive == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .fileExporter(isPresented: $choosingDestination, document: archive, contentType: .zip,
            defaultFilename: model.recordingArchiveName(recording)) { outcome in
            // The system error can name the chosen folder, so only a fixed message is shown.
            switch outcome {
            case .success: saveFailed = false; saved = true
            case .failure: saveFailed = true
            }
        }
        .task { await build() }
        .onDisappear {
            guard let file = archive?.url else { return }
            archive = nil
            Task { await model.releaseRecordingArchive(file) }
        }
    }

    private var gameName: String {
        LauncherGame.all.first { $0.id == recording.game }.map(model.editionDisplayName) ?? recording.game
    }

    @ViewBuilder private var status: some View {
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        } else if saveFailed {
            Label("The file couldn't be saved there. Choose another place and try again.", systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        } else if saved {
            Text("Saved. You can attach the file to a bug report.")
        } else if archive != nil {
            Text("Ready. The file summary.txt inside explains what happened during the session.",
                comment: "summary.txt is a file name, keep it unchanged")
        } else {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Removing private details…")
            }
        }
    }

    private func build() async {
        do {
            let file = try await model.makeRecordingArchive(recording)
            // Closed while the copy was being built: nobody will save it.
            guard !Task.isCancelled else {
                await model.releaseRecordingArchive(file)
                return
            }
            archive = DiagnosticZip(url: file)
        } catch {
            switch launcherError(error) {
            case .cancelled: dismiss()
            // The recording was removed meanwhile, or another copy is being made.
            case .busy: failure = String(localized: "This recording can't be saved right now. Try again in a moment.")
            case let error: failure = error.userMessage
            }
        }
    }
}
