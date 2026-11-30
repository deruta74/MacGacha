// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AVFoundation
import CoreMedia
import Foundation

@MainActor protocol LegacyVideoRendering: AnyObject {
    var isReady: Bool { get }
    var hasFailed: Bool { get }
    func requestMediaData(_ notify: @escaping @MainActor @Sendable () -> Void)
    func stopRequestingMediaData()
    func enqueue(_ sample: CMSampleBuffer)
    func flush(removingDisplayedImage: Bool, completion: (@Sendable () -> Void)?)
}

@MainActor final class LegacyLayerVideoSink: BackdropVideoSink {
    private let layer: AVSampleBufferDisplayLayer
    private let renderer: any LegacyVideoRendering
    let synchronizer: AVSampleBufferRenderSynchronizer
    private var observer: (any NSObjectProtocol)?
    private var revision = UUID()
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, any Error>)?
    var onReady: (@MainActor @Sendable () -> Void)?
    var isDisplayable: Bool { layer.isReadyForDisplay }
    var currentTime: CMTime { synchronizer.currentTime() }

    init(layer: AVSampleBufferDisplayLayer, renderer: (any LegacyVideoRendering)? = nil) {
        self.layer = layer
        let synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        self.synchronizer = synchronizer
        self.renderer = renderer ?? LegacyAVVideoRenderer(layer: layer, synchronizer: synchronizer)
        synchronizer.setRate(0, time: .zero)
        observer = NotificationCenter.default.addObserver(forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
            object: layer, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in self?.onReady?() }
            }
    }

    func prepare() async {
        cancelPendingEnqueue()
        await withCheckedContinuation { continuation in
            renderer.flush(removingDisplayedImage: true) { continuation.resume() }
        }
    }

    func enqueue(_ frame: BackdropFrame) async throws {
        let revision = self.revision
        while true {
            try Task.checkCancellation()
            guard revision == self.revision else { throw CancellationError() }
            guard !renderer.hasFailed else { throw WebMDemuxer.invalid() }
            if renderer.isReady { break }
            try await waitForReadiness()
        }
        renderer.enqueue(try frame.makeSampleBuffer())
        guard !renderer.hasFailed else { throw WebMDemuxer.invalid() }
    }

    private func waitForReadiness() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                precondition(waiter == nil, "The backdrop pump enqueues one frame at a time")
                waiter = (id, continuation)
                renderer.requestMediaData { [weak self] in self?.rendererDidChange(id) }
                rendererDidChange(id)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishWait(id, with: .failure(CancellationError())) }
        }
    }

    private func rendererDidChange(_ id: UUID) {
        guard waiter?.id == id else { return }
        if renderer.hasFailed {
            finishWait(id, with: .failure(WebMDemuxer.invalid()))
        } else if renderer.isReady {
            finishWait(id, with: .success(()))
        }
    }

    private func finishWait(_ id: UUID, with result: Result<Void, any Error>) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        renderer.stopRequestingMediaData()
        waiter.continuation.resume(with: result)
    }

    private func cancelPendingEnqueue() {
        revision = UUID()
        if let waiter { finishWait(waiter.id, with: .failure(CancellationError())) }
    }

    func setPlaying(_ playing: Bool) { synchronizer.setRate(playing ? 1 : 0, time: .invalid) }
    func align(to time: CMTime) { synchronizer.setRate(1, time: time) }

    func flush() {
        cancelPendingEnqueue()
        renderer.flush(removingDisplayedImage: true, completion: nil)
        synchronizer.setRate(0, time: .zero)
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        flush()
    }
}

/// AVFoundation replaces these renderer calls with the receiver in macOS 27.
@available(macOS, deprecated: 27)
@MainActor private final class LegacyAVVideoRenderer: LegacyVideoRendering {
    private let renderer: AVSampleBufferVideoRenderer
    private var statusObservation: NSKeyValueObservation?
    var isReady: Bool { renderer.isReadyForMoreMediaData }
    var hasFailed: Bool { renderer.status == .failed }

    init(layer: AVSampleBufferDisplayLayer, synchronizer: AVSampleBufferRenderSynchronizer) {
        renderer = layer.sampleBufferRenderer
        synchronizer.addRenderer(renderer)
    }

    func requestMediaData(_ notify: @escaping @MainActor @Sendable () -> Void) {
        // Readiness alone cannot wake an enqueue after a renderer failure.
        statusObservation = renderer.observe(\.status, options: [.new]) { _, change in
            if change.newValue == .failed { DispatchQueue.main.async { notify() } }
        }
        renderer.requestMediaDataWhenReady(on: .main) { MainActor.assumeIsolated { notify() } }
    }

    func stopRequestingMediaData() {
        renderer.stopRequestingMediaData()
        statusObservation?.invalidate()
        statusObservation = nil
    }

    func enqueue(_ sample: CMSampleBuffer) { renderer.enqueue(sample) }

    func flush(removingDisplayedImage: Bool, completion: (@Sendable () -> Void)?) {
        renderer.flush(removingDisplayedImage: removingDisplayedImage, completionHandler: completion)
    }
}
