// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import CoreGraphics
import LauncherCore

struct GameWindowInfo: Sendable {
    let ownerPID: Int32
    let width: Double
    let height: Double
    var alpha: Double = 1
}

protocol GameWindowProviding: Sendable {
    func visibleWindowOwner(ownerPIDs: Set<Int32>) async -> Int32?
}

/// Queries public window geometry and ownership only; window titles and image
/// capture APIs are intentionally excluded, so detection needs no recording grant.
struct GameWindowDetector: GameWindowProviding {
    let windows: @Sendable () async -> [GameWindowInfo]

    init(windows: @escaping @Sendable () async -> [GameWindowInfo] = Self.onScreenWindows) {
        self.windows = windows
    }

    func visibleWindowOwner(ownerPIDs: Set<Int32>) async -> Int32? {
        guard !ownerPIDs.isEmpty else { return nil }
        // Wine can put a transparent or one-point helper ahead of the game.
        // Keep the frontmost owner when two usable windows have equal area.
        var owner: Int32?
        var largestArea = 0.0
        for window in await windows() where ownerPIDs.contains(window.ownerPID) {
            guard window.alpha.isFinite, window.alpha > 0, window.width > 1, window.height > 1 else { continue }
            let area = window.width * window.height
            guard area.isFinite, area > largestArea else { continue }
            largestArea = area
            owner = window.ownerPID
        }
        return owner
    }

    private static func onScreenWindows() async -> [GameWindowInfo] {
        (try? await BlockingIO.run {
            guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
                return []
            }
            return windows.compactMap { window in
                guard let pid = window[kCGWindowOwnerPID as String] as? NSNumber,
                    let bounds = window[kCGWindowBounds as String] as? [String: Any],
                    let width = bounds["Width"] as? NSNumber,
                    let height = bounds["Height"] as? NSNumber else { return nil }
                let alpha = window[kCGWindowAlpha as String] as? NSNumber
                return GameWindowInfo(ownerPID: pid.int32Value, width: width.doubleValue,
                    height: height.doubleValue, alpha: alpha?.doubleValue ?? 1)
            }
        }) ?? []
    }
}

@MainActor protocol LaunchWindowActions: AnyObject {
    var launcherIsActive: Bool { get }
    func focusGame(ownerPID: Int32)
    func minimize()
    func restore()
}

@MainActor final class SystemLaunchWindowActions: LaunchWindowActions {
    private weak var launcherWindow: NSWindow?

    var launcherIsActive: Bool { NSApp.isActive }

    func focusGame(ownerPID: Int32) {
        guard ownerPID != ProcessInfo.processInfo.processIdentifier,
            let game = NSRunningApplication(processIdentifier: ownerPID),
            !game.isTerminated, game.activationPolicy != .prohibited else { return }
        NSApp.yieldActivation(to: game)
        _ = game.activate(from: .current, options: [])
    }

    func minimize() {
        launcherWindow = NSApp.windows.first(where: \.isMainWindow)
        launcherWindow?.miniaturize(nil)
    }

    func restore() {
        launcherWindow?.deminiaturize(nil)
        NSApp.activate()
        launcherWindow = nil
    }
}

/// Observation is independent of launch supervision: ending cancels both timers;
/// fallback minimization never declares the game ready without a game window.
@MainActor final class LaunchWindowCoordinator {
    private let detector: any GameWindowProviding
    private let actions: any LaunchWindowActions
    private let sleep: @Sendable (Duration) async throws -> Void
    private var polling: Task<Void, Never>?
    private var fallback: Task<Void, Never>?
    private var active: (game: String, generation: UUID)?
    private var minimized = false

    init(detector: any GameWindowProviding = GameWindowDetector(),
        actions: any LaunchWindowActions = SystemLaunchWindowActions(),
        clock: any Clock<Duration> = ContinuousClock()) {
        self.detector = detector; self.actions = actions
        self.sleep = { try await clock.sleep(for: $0) }
    }

    func running(gameID: String, transferFocus: Bool = false, processIDs: @escaping @Sendable () async -> [Int32],
        markReady: @escaping @Sendable () async -> Void) {
        if active?.game == gameID { return }
        cancel()
        let generation = UUID()
        active = (gameID, generation); minimized = false
        let detector = detector, sleep = sleep
        polling = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let pids = await processIDs()
                    let owner = await detector.visibleWindowOwner(ownerPIDs: Set(pids))
                    guard !Task.isCancelled, self?.active?.generation == generation else { return }
                    if let owner {
                        // A ready event can cancel this observer during markReady.
                        // Hand off once, before minimizing, only if we still have focus.
                        if transferFocus, let self, self.actions.launcherIsActive {
                            self.actions.focusGame(ownerPID: owner)
                        }
                        await markReady()
                        guard !Task.isCancelled, self?.active?.generation == generation else { return }
                        self?.ready(gameID: gameID)
                        return
                    }
                    try await sleep(.milliseconds(500))
                }
            } catch { /* Session end cancels observation. */ }
        }
        fallback = Task { [weak self] in
            do {
                try await sleep(.seconds(20))
                guard !Task.isCancelled, self?.active?.generation == generation else { return }
                self?.minimizeOnce()
            } catch { /* Session end cancels the fallback. */ }
        }
    }

    func ready(gameID: String) {
        guard active?.game == gameID else { return }
        minimizeOnce()
        fallback?.cancel(); fallback = nil
        polling?.cancel(); polling = nil
    }

    func ended(gameID: String) {
        guard active?.game == gameID else { return }
        cancel(); active = nil
        actions.restore(); minimized = false
    }

    private func minimizeOnce() {
        guard !minimized else { return }
        minimized = true; actions.minimize()
    }

    private func cancel() {
        polling?.cancel(); polling = nil
        fallback?.cancel(); fallback = nil
    }

    deinit { polling?.cancel(); fallback?.cancel() }
}
