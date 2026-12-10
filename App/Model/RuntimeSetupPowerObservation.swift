// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import CoreFoundation
import IOKit.ps

/// Invalidates the launch-readiness policy when macOS changes power source.
/// LaunchManager still performs the authoritative probe for every fresh launch.
@MainActor final class RuntimeSetupPowerObservation {
    private var source: CFRunLoopSource?
    private var onChange: (@MainActor () -> Void)?

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        guard source == nil else { return }
        let created = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            MainActor.assumeIsolated {
                let observation = Unmanaged<RuntimeSetupPowerObservation>.fromOpaque(context).takeUnretainedValue()
                observation.onChange?()
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        guard let created else { return }
        source = created
        CFRunLoopAddSource(CFRunLoopGetMain(), created, .commonModes)
    }

    func stop() {
        onChange = nil
        if let source { CFRunLoopSourceInvalidate(source) }
        source = nil
    }

    isolated deinit { stop() }
}
