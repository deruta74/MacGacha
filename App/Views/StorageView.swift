// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import LauncherCore
import SwiftUI

/// Where MacGacha's disk space goes, and what can be removed safely.
struct StorageView: View {
    @Environment(AppModel.self) private var model
    @State private var confirming: StorageCleanupCandidate?
    @State private var confirmingAll = false
    @State private var refreshTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            if let snapshot = model.storage {
                VStack(alignment: .leading, spacing: 20) {
                    MaintenanceSection("Games") {
                        if editions(snapshot).isEmpty {
                            Text("No games installed.")
                                .foregroundStyle(.secondary)
                                .padding(14)
                        } else {
                            gamesGrid(snapshot)
                        }
                    }
                    MaintenanceSection("Shared") {
                        StorageRow("Wine and graphics layers") { size(snapshot.runtimes) }
                        Divider().padding(.leading, 14)
                        StorageRow("Logs") { size(snapshot.logs) }
                        Divider().padding(.leading, 14)
                        StorageRow("Art and events") { size(Self.sum(snapshot.artCache, snapshot.eventsCache)) }
                    }
                    MaintenanceSection("Can be freed",
                        footer: "Game folders, the versions games use and anything a running game or file recovery needs are never listed here.") {
                        if snapshot.candidates.isEmpty {
                            Text("Nothing to clean up.")
                                .foregroundStyle(.secondary)
                                .padding(14)
                        }
                        ForEach(Array(snapshot.candidates.enumerated()), id: \.element.id) { index, candidate in
                            if index > 0 { Divider().padding(.leading, 14) }
                            candidateRow(candidate)
                        }
                    } accessory: {
                        if snapshot.candidates.count > 1 {
                            Button("Remove All…") { confirmingAll = true }
                                .controlSize(.small)
                                .disabled(model.storageCleanupInProgress)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if model.isRefreshingStorage || model.storageCleanupInProgress {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                }
            }
        }
        .task {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "MacGachaDebugStorage") { return }
            #endif
            await scan()
        }
        .onDisappear { refreshTask?.cancel() }
        .confirmationDialog(confirming.map(title) ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming) { candidate in
            Button("Remove \(ByteSize.text(candidate.bytes))", role: .destructive) {
                Task {
                    do { try await model.cleanUp(candidate) }
                    catch { if launcherError(error) != .cancelled { model.show(error) } }
                }
            }
        } message: { candidate in
            Text(detail(candidate))
        }
        .confirmationDialog("Remove everything listed under Can be freed?", isPresented: $confirmingAll) {
            if let candidates = model.storage?.candidates, !candidates.isEmpty {
                Button("Remove All (\(ByteSize.text(candidates.reduce(0) { $0 + $1.bytes })))", role: .destructive) {
                    Task {
                        do { try await model.cleanUp(candidates) }
                        catch { if launcherError(error) != .cancelled { model.show(error) } }
                    }
                }
            }
        } message: {
            Text("Game folders, pre-downloads and the versions your games use stay.")
        }
    }

    private func gamesGrid(_ snapshot: StorageSnapshot) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                Text("Game files").gridColumnAlignment(.trailing)
                Text("Wine prefix").gridColumnAlignment(.trailing)
                Text("Pre-download").gridColumnAlignment(.trailing)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(editions(snapshot)) { edition in
                GridRow {
                    Text(gameName(edition.id)).frame(maxWidth: .infinity, alignment: .leading)
                    size(edition.game)
                    size(edition.prefixes)
                    size(edition.preDownload)
                }
            }
        }
        .padding(14)
    }

    private func candidateRow(_ candidate: StorageCleanupCandidate) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title(candidate))
                Text(detail(candidate))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(ByteSize.text(candidate.bytes)).monospacedDigit().foregroundStyle(.secondary)
            Button("Remove…") { confirming = candidate }
                .disabled(model.storageCleanupInProgress)
        }
        .padding(14)
    }

    /// The walk can take a while on big drives, so a manual refresh replaces the previous one
    /// and closing the panel stops it instead of leaving it running in the background.
    private func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { await scan() }
    }

    private func scan() async {
        do { try await model.refreshStorage() }
        catch { if launcherError(error) != .cancelled { model.show(error) } }
    }

    /// Editions with nothing on disk would only add rows of zeros.
    private func editions(_ snapshot: StorageSnapshot) -> [EditionStorage] {
        snapshot.editions.filter { edition in
            [edition.game, edition.prefixes, edition.preDownload].contains { $0 == .unavailable || ($0.bytes ?? 0) > 0 }
        }
    }

    @ViewBuilder private func size(_ size: StorageSize) -> some View {
        switch size {
        case .available(let bytes):
            Text(bytes > 0 ? ByteSize.text(bytes) : "—").monospacedDigit()
        case .unavailable:
            Text("Drive not connected").foregroundStyle(.secondary)
        }
    }

    private static func sum(_ a: StorageSize, _ b: StorageSize) -> StorageSize {
        guard let x = a.bytes, let y = b.bytes else { return .unavailable }
        return .available(x + y)
    }

    private func gameName(_ id: String?) -> String {
        guard let id else { return "" }
        return LauncherGame.all.first { $0.id == id }.map(model.editionDisplayName) ?? id
    }

    private func title(_ candidate: StorageCleanupCandidate) -> String {
        switch candidate.kind {
        case .foreignPreDownload:
            return String(localized: "Yaagl pre-download for \(gameName(candidate.gameID))", comment: "Storage cleanup item; the argument is a game name")
        case .orphanedPrefix:
            if let game = candidate.gameID {
                return String(localized: "Old Wine prefix of \(gameName(game))", comment: "Storage cleanup item; the argument is a game name")
            }
            return String(localized: "Unused Wine prefix")
        case .runtimeVersion:
            return model.rows.first { $0.id == candidate.runtimeID }.map { $0.summary ?? "\($0.kindName) \($0.version)" }
                ?? String(localized: "Unused dependency version")
        case .oldSessionLog:
            if let game = candidate.gameID {
                return String(localized: "Older session logs of \(gameName(game))", comment: "Storage cleanup item; the argument is a game name")
            }
            return String(localized: "Older session logs")
        case .recording:
            return String(localized: "Recording of \(gameName(candidate.gameID))", comment: "Storage cleanup item; the argument is a game name")
        case .inactiveRegionCache:
            return candidate.region == .mainlandChina
                ? String(localized: "Art and events of the Mainland China region")
                : String(localized: "Art and events of the Global region")
        }
    }

    private func detail(_ candidate: StorageCleanupCandidate) -> String {
        switch candidate.kind {
        case .foreignPreDownload:
            String(localized: "Yaagl left these files in the game folder. MacGacha doesn’t use them, and the game doesn’t need them.")
        case .orphanedPrefix:
            String(localized: "No game uses it anymore. It may still hold game settings and album entries. MacGacha copies whatever is missing into a new prefix the first time you play, and again when you choose Copy Game Data from Older Prefixes in the game settings. Game files and saved logins are in the game folder and stay.")
        case .runtimeVersion:
            String(localized: "No game uses this version and it isn't pinned. You can install it again from Dependencies.")
        case .oldSessionLog:
            String(localized: "The newest log of each game stays for bug reports.")
        case .recording:
            if let date = candidate.recordedAt {
                String(localized: "Detailed logs of one launch in Debug mode, \(date.formatted(date: .abbreviated, time: .shortened)).",
                    comment: "The argument is a date and time")
            } else {
                String(localized: "Detailed logs of one launch in Debug mode.")
            }
        case .inactiveRegionCache:
            String(localized: "Downloaded again when you switch to that region.")
        }
    }
}

/// One labeled size inside a card.
private struct StorageRow<Value: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let value: Value

    init(_ title: LocalizedStringResource, @ViewBuilder value: () -> Value) {
        self.title = title
        self.value = value()
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            value.foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
