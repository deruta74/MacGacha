// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit

@MainActor extension LauncherAppDelegate {
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let model = dockModel else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for game in model.dockGames {
            let item = NSMenuItem(title: game.playTitle, action: #selector(playDockGame(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = game.id
            item.isEnabled = game.canPlay
            menu.addItem(item)
        }
        if let running = model.dockRunningGame {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let item = NSMenuItem(title: running.name, action: nil, keyEquivalent: "")
            item.state = .on
            item.isEnabled = false
            menu.addItem(item)
            if model.activeRecording(for: running.id) != nil {
                if let target = model.recordingMarkerTarget(running.id) {
                    let marker = NSMenuItem(title: model.recordingMarkerTitle, action: #selector(markDockRecording(_:)), keyEquivalent: "")
                    marker.target = self
                    marker.representedObject = target
                    menu.addItem(marker)
                }
                let capture = NSMenuItem(title: model.captureFreezeTitle, action: #selector(captureDockFreeze(_:)), keyEquivalent: "")
                capture.target = self
                capture.representedObject = running.id
                capture.isEnabled = model.canCaptureFreeze(running.id)
                menu.addItem(capture)
            }
        }
        return menu
    }

    @objc private func playDockGame(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockModel?.playFromDock(id)
    }

    @objc private func markDockRecording(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? RecordingMarkerTarget, let model = dockModel else { return }
        Task { await model.markRecording(target) }
    }

    @objc private func captureDockFreeze(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockModel?.startFreezeCapture(id)
    }
}
