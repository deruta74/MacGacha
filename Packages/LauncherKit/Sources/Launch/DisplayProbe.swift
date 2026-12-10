// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import ColorSync
import CoreGraphics
import Foundation

public struct ConnectedDisplay: Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let isMain: Bool
    public init(id: String, name: String, isMain: Bool) { self.id = id; self.name = name; self.isMain = isMain }
}

public protocol DisplayProbe: Sendable {
    /// Wine numbers the main display first; a failed probe returns an empty list.
    func connectedDisplays() -> [ConnectedDisplay]
    /// Refresh of the display containing the observed game window, if known.
    /// The system implementation uses only public geometry and ownership data.
    func refreshHz(forGamePID pid: Int32) -> Double?
}

public extension DisplayProbe {
    func refreshHz(forGamePID pid: Int32) -> Double? { nil }
}

public struct FixedDisplayProbe: DisplayProbe {
    private let displays: [ConnectedDisplay]
    private let gameRefreshHz: Double?
    public init(_ displays: [ConnectedDisplay] = [], gameRefreshHz: Double? = nil) {
        self.displays = displays; self.gameRefreshHz = gameRefreshHz
    }
    public func connectedDisplays() -> [ConnectedDisplay] { displays }
    public func refreshHz(forGamePID pid: Int32) -> Double? { gameRefreshHz }
}

/// CoreGraphics-only: callers on launch supervision never need the main actor.
/// The app enriches names from NSScreen on the main actor.
public struct SystemDisplayProbe: DisplayProbe {
    package enum DisplayList: Sendable, Equatable { case active, online }
    package typealias Enumeration = @Sendable (DisplayList) -> [(display: ConnectedDisplay, mirrors: Bool)]
    private let enumerate: Enumeration
    public init() { enumerate = Self.systemDisplays }
    package init(enumerate: @escaping Enumeration) { self.enumerate = enumerate }

    // Wine's cocoa_display.m enumerates online displays, including sleeping ones.
    public func connectedDisplays() -> [ConnectedDisplay] { Self.ordered(enumerate(.online)) }

    private static func systemDisplays(_ list: DisplayList) -> [(display: ConnectedDisplay, mirrors: Bool)] {
        let getDisplayList = list == .online ? CGGetOnlineDisplayList : CGGetActiveDisplayList
        var count: UInt32 = 0
        guard getDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard getDisplayList(count, &ids, &count) == .success else { return [] }
        let main = CGMainDisplayID()
        var candidates: [(display: ConnectedDisplay, mirrors: Bool)] = []
        for id in ids.prefix(Int(count)) {
            let mirrors = CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
            // Keep the mirror source; only displays mirroring another are skipped.
            if mirrors { continue }
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                let name = CFUUIDCreateString(nil, uuid) else { return [] }
            candidates.append((ConnectedDisplay(id: name as String, name: "", isMain: id == main), false))
        }
        return candidates
    }

    public func refreshHz(forGamePID pid: Int32) -> Double? {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let gameWindows: [CGRect] = windows.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                let bounds = window[kCGWindowBounds as String] as? [String: Any],
                let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                rect.origin.x.isFinite, rect.origin.y.isFinite,
                rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return nil }
            return rect
        }
        var count: UInt32 = 0
        guard !gameWindows.isEmpty, CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return nil }
        let displays = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .map { (id: $0, bounds: CGDisplayBounds($0)) }
        guard let id = Self.windowDisplay(windows: gameWindows, displays: displays),
            let hz = CGDisplayCopyDisplayMode(id)?.refreshRate, hz.isFinite, hz > 0 else { return nil }
        return hz
    }

    /// Treat multiple displays or an equal overlap as unknown, rather than
    /// diagnosing a mismatch against the requested monitor.
    static func windowDisplay(windows: [CGRect], displays: [(id: CGDirectDisplayID, bounds: CGRect)]) -> CGDirectDisplayID? {
        var match: CGDirectDisplayID?
        for window in windows {
            let overlaps = displays.compactMap { display -> (CGDirectDisplayID, CGFloat)? in
                let rect = window.intersection(display.bounds)
                guard !rect.isNull, !rect.isEmpty else { return nil }
                return (display.id, rect.width * rect.height)
            }
            guard let primary = overlaps.max(by: { $0.1 < $1.1 }),
                overlaps.filter({ $0.1 == primary.1 }).count == 1,
                match == nil || match == primary.0 else { return nil }
            match = primary.0
        }
        return match
    }

    /// Stable partition: preserve CoreGraphics order among the non-main displays.
    public static func ordered(_ candidates: [(display: ConnectedDisplay, mirrors: Bool)]) -> [ConnectedDisplay] {
        let displays = candidates.filter { !$0.mirrors }.map(\.display)
        return displays.filter(\.isMain) + displays.filter { !$0.isMain }
    }
}
